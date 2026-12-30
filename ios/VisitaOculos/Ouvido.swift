import AVFoundation
import Speech
import os

/// Uma fala reconhecida. Início e fim em segundos do relógio do aparelho (1970), o mesmo do Date.now() da página.
struct Fala: Sendable {
    var id = 0
    let texto: String
    let confianca: Double?
    let inicio, fim: Double
}

/// O reconhecedor conta o tempo pelo som que recebeu; o microfone para e volta. Isto traduz um no outro.
struct RelogioDoSom {
    private var marcos: [(som: Double, folga: Double)] = []
    private(set) var total = 0.0

    /// `agora`: hora em que o pedaço terminou de chegar
    mutating func soma(_ duracao: Double, agora: Double) {
        let folga = agora - duracao - total
        if marcos.isEmpty || abs(folga - marcos.last!.folga) > 0.15 {
            marcos.append((total, folga))
            if marcos.count > 200 { marcos.removeFirst() }
        }
        total += duracao
    }

    func real(_ som: Double) -> Double { som + ((marcos.last { $0.som <= som + 0.001 } ?? marcos.first)?.folga ?? 0) }
}

protocol MotorDeFala: Sendable {
    func recebe(_ b: AVAudioPCMBuffer)
    /// A pessoa parou de falar: transforma em final o que está em andamento
    func fechaFrase()
    func contexto(_ palavras: [String])
    func desliga()
}

enum Escutado: Sendable { case parcial(Fala), final(Fala), acabou(String) }
typealias AoEscutar = @Sendable (Escutado) -> Void

/// Segundo ouvido: a transcrição da Apple, feita no aparelho, em português do Brasil. Usa o mesmo som que já vai para o
/// servidor, sem abrir outro microfone. Só trabalha enquanto a página pede, para não esquentar o telefone à toa.
@MainActor
final class Ouvido {
    nonisolated static let base = ["Claude", "GHE", "CA", "PGR", "PCMSO", "SOC", "EPI", "escaneia", "extintor", "mezanino", "coifa", "torno", "esmerilhadeira"]

    /// Por onde a thread do microfone entrega o som
    nonisolated let entrada = OSAllocatedUnfairLock<(any MotorDeFala)?>(initialState: nil)
    private var palavras = Ouvido.base
    private var falas: [Fala] = []
    private var parcial: Fala?
    private var mudou = Date.distantFuture
    private var pedido = Date.distantPast
    private var vez: Task<Void, Never>?
    private var caiu: String?
    private var ultimoId = 0
    private(set) var estado = "parado"
    private(set) var motor = ""

    nonisolated init() {}

    /// Falas finais desde a última chamada e a que está em andamento
    func tira() -> (falas: [Fala], parcial: Fala?) {
        pedido = Date()
        if vez == nil { vez = Task { await trabalha(); vez = nil } }
        defer { falas = [] }
        return (falas, parcial)
    }

    /// Soma às palavras de sempre as que a página mandar. A Apple pede no máximo 100, curtas.
    func vocabulario(_ novas: [String]) -> Int {
        var vistas = Set<String>()
        palavras = Array((Ouvido.base + novas.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40)) })
            .filter { !$0.isEmpty && vistas.insert($0.lowercased()).inserted }.prefix(100))
        entrada.withLock { $0 }?.contexto(palavras)
        return palavras.count
    }

    private var querem: Bool { Date().timeIntervalSince(pedido) < 20 && ProcessInfo.processInfo.thermalState != .critical }

    private func trabalha() async {
        var pausa = 2.0
        while querem {
            caiu = nil
            estado = "abrindo"
            let ao: AoEscutar = { e in Task { @MainActor [weak self] in self?.ouviu(e) } }
            do {
                let m = try await abre(ao)
                entrada.withLock { $0 = m }
                estado = "ouvindo"
                let comeco = Date()
                while querem, caiu == nil {
                    try? await Task.sleep(for: .milliseconds(200))
                    if Date().timeIntervalSince(mudou) > 1.5 { mudou = .distantFuture; m.fechaFrase() }
                }
                entrada.withLock { $0 = nil }
                m.desliga()
                if Date().timeIntervalSince(comeco) > 30 { pausa = 2 }
            } catch { caiu = (error as? Falha)?.texto ?? error.localizedDescription }
            parcial = nil
            mudou = .distantFuture
            guard let caiu else { break }
            estado = "erro: \(caiu)"
            try? await Task.sleep(for: .seconds(pausa))
            pausa = min(pausa * 2, 60)
        }
        if caiu == nil { estado = ProcessInfo.processInfo.thermalState == .critical ? "parado pelo calor" : "parado" }
    }

    private func abre(_ ao: @escaping AoEscutar) async throws -> any MotorDeFala {
        if #available(iOS 26, macOS 26, *) {
            do {
                if let m = try await Analisador(palavras, ao, baixando: { self.estado = "baixando o português" }) { motor = "analisador"; return m }
            } catch { print("[Ouvido] analisador: \(error)") }
        }
        let m = try await Reconhecedor(palavras, ao)
        motor = "reconhecedor"
        return m
    }

    private func ouviu(_ e: Escutado) {
        switch e {
        case .parcial(let f):
            guard !f.texto.isEmpty else { return }
            if let p = parcial, Ouvido.recomecou(p, f) { guarda(p) }
            if f.texto != parcial?.texto { mudou = Date() }
            parcial = f
        case .final(let f):
            if let p = parcial, f.texto.isEmpty || Ouvido.recomecou(p, f) { guarda(p) }
            parcial = nil
            mudou = .distantFuture
            if !f.texto.isEmpty { guarda(f) }
        case .acabou(let por): caiu = por
        }
    }

    /// Depois de uma pausa o reconhecedor às vezes joga fora o que já tinha entendido e começa outro texto.
    /// O trecho antigo não volta como final: fica guardado aqui, sem confiança, porque a Apple não o confirmou.
    nonisolated static func recomecou(_ antes: Fala, _ agora: Fala) -> Bool {
        let palavras = { (f: Fala) in Set(f.texto.lowercased().split { !$0.isLetter && !$0.isNumber }) }
        let velhas = palavras(antes)
        return velhas.count > 1 && velhas.isDisjoint(with: palavras(agora))
    }

    private func guarda(_ f: Fala) {
        var f = f
        ultimoId += 1
        f.id = ultimoId
        falas.append(f)
        if falas.count > 200 { falas.removeFirst() }
    }
}

/// iOS 26 em diante. DictationTranscriber, e não SpeechTranscriber: é nele que a Apple documenta o vocabulário de contexto.
@available(iOS 26, macOS 26, *)
final class Analisador: MotorDeFala, @unchecked Sendable {
    private let analisador: SpeechAnalyzer
    private let formato: AVAudioFormat
    private let fio: AsyncStream<AnalyzerInput>.Continuation
    private let relogio = OSAllocatedUnfairLock(initialState: RelogioDoSom())
    private let entendido = OSAllocatedUnfairLock<CMTime?>(initialState: nil)   // até onde vai o texto em andamento
    private var conversor: AVAudioConverter?
    private var leitura: Task<Void, Never>?

    /// nil quando este aparelho não tem o português do Brasil
    @MainActor
    init?(_ palavras: [String], _ ao: @escaping AoEscutar, baixando: () -> Void) async throws {
        guard let l = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: "pt-BR")), l.region?.identifier == "BR" else { return nil }
        let t = DictationTranscriber(locale: l, contentHints: [], transcriptionOptions: [.punctuation],
                                     reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange, .transcriptionConfidence])
        if let p = try await AssetInventory.assetInstallationRequest(supporting: [t]) {
            baixando()
            try await p.downloadAndInstall()
        }
        guard let f = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [t]) else { return nil }
        formato = f
        analisador = SpeechAnalyzer(modules: [t])
        let (som, fio) = AsyncStream.makeStream(of: AnalyzerInput.self)
        self.fio = fio
        let c = AnalysisContext()
        c.contextualStrings[.general] = palavras
        try await analisador.setContext(c)
        try await analisador.start(inputSequence: som)
        let (relogio, entendido) = (relogio, entendido)
        leitura = Task.detached {
            do {
                for try await r in t.results {
                    var soma = 0.0, letras = 0
                    for p in r.text.runs { if let c = p.transcriptionConfidence { let n = r.text[p.range].characters.count; soma += c * Double(n); letras += n } }
                    // a faixa do resultado conta o silêncio antes da fala; a das palavras, não
                    let palavras = r.text.runs.compactMap(\.audioTimeRange)
                    let (de, ate) = (palavras.first?.start ?? r.range.start, palavras.last?.end ?? r.range.end)
                    let (i, f) = relogio.withLock { ($0.real(de.seconds), $0.real(ate.seconds)) }
                    let fala = Fala(texto: String(r.text.characters).trimmingCharacters(in: .whitespacesAndNewlines),
                                    confianca: letras > 0 ? soma / Double(letras) : nil, inicio: i, fim: f)
                    entendido.withLock { $0 = r.isFinal ? nil : r.range.end }
                    ao(r.isFinal ? .final(fala) : .parcial(fala))
                }
                if !Task.isCancelled { ao(.acabou("o reconhecimento parou")) }
            } catch { if !Task.isCancelled { ao(.acabou(error.localizedDescription)) } }
        }
    }

    func recebe(_ b: AVAudioPCMBuffer) {
        guard let s = Conversa.converte(b, para: formato, &conversor) else { return }
        relogio.withLock { $0.soma(Double(s.frameLength) / formato.sampleRate, agora: Date().timeIntervalSince1970) }
        fio.yield(AnalyzerInput(buffer: s))
    }

    /// Só até a última palavra entendida: o que a pessoa já emendou fica inteiro para a frase seguinte
    func fechaFrase() {
        guard let ate = entendido.withLock({ $0 }) else { return }
        Task { [analisador] in try? await analisador.finalize(through: ate) }
    }

    func contexto(_ palavras: [String]) {
        let c = AnalysisContext()
        c.contextualStrings[.general] = palavras
        Task { [analisador] in try? await analisador.setContext(c) }
    }

    func desliga() {
        fio.finish()
        leitura?.cancel()
        Task { [analisador] in await analisador.cancelAndFinishNow() }
    }
}

/// Reserva, para iPhone antes do iOS 26. Também no aparelho: sem o português baixado não funciona, e não manda som a ninguém.
final class Reconhecedor: MotorDeFala, @unchecked Sendable {
    private final class Frase: @unchecked Sendable {
        let pedido = SFSpeechAudioBufferRecognitionRequest()
        let relogio = OSAllocatedUnfairLock(initialState: RelogioDoSom())
        let nasceu = Date()
        var tarefa: SFSpeechRecognitionTask?
    }
    private let atual = OSAllocatedUnfairLock<Frase?>(uncheckedState: nil)
    private let palavras: OSAllocatedUnfairLock<[String]>
    private let quem: SFSpeechRecognizer
    private let ao: AoEscutar

    @MainActor
    init(_ palavras: [String], _ ao: @escaping AoEscutar) async throws {
        guard let q = SFSpeechRecognizer(locale: Locale(identifier: "pt-BR")), q.supportsOnDeviceRecognition else {
            throw Falha(texto: "Este iPhone não reconhece português sem internet")
        }
        guard await Self.pode() else { throw Falha(texto: "Libere o reconhecimento de fala em Ajustes, Visita Óculos") }
        quem = q
        self.ao = ao
        self.palavras = OSAllocatedUnfairLock(initialState: palavras)
        abre()
    }

    private nonisolated static func pode() async -> Bool {
        await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) } }
    }

    /// Um pedido por frase: a Apple corta cada um em cerca de um minuto. O novo abre antes de o velho fechar, para não perder som.
    private func abre() {
        let f = Frase()
        f.pedido.requiresOnDeviceRecognition = true
        f.pedido.shouldReportPartialResults = true
        f.pedido.addsPunctuation = true
        f.pedido.taskHint = .dictation
        f.pedido.contextualStrings = palavras.withLock { $0 }
        f.tarefa = quem.recognitionTask(with: f.pedido) { [weak self] r, e in
            guard let self else { return }
            if let r {
                let t = r.bestTranscription, s = t.segments
                let (i, z) = f.relogio.withLock { ($0.real(s.first?.timestamp ?? 0), $0.real((s.last?.timestamp ?? 0) + (s.last?.duration ?? 0))) }
                let c = r.isFinal && !s.isEmpty ? s.reduce(0.0) { $0 + Double($1.confidence) } / Double(s.count) : nil
                let fala = Fala(texto: t.formattedString, confianca: c, inicio: i, fim: z)
                self.ao(r.isFinal ? .final(fala) : .parcial(fala))
            }
            guard r?.isFinal == true || e != nil, self.atual.withLockUnchecked({ $0 === f }) else { return }
            if let e, Date().timeIntervalSince(f.nasceu) < 1 { self.ao(.acabou(e.localizedDescription)) } else { self.abre() }
        }
        let velha = atual.withLockUnchecked { a in
            defer { a = f }
            return a
        }
        velha?.pedido.endAudio()
    }

    func recebe(_ b: AVAudioPCMBuffer) {
        guard let f = atual.withLockUnchecked({ $0 }) else { return }
        f.relogio.withLock { $0.soma(Double(b.frameLength) / b.format.sampleRate, agora: Date().timeIntervalSince1970) }
        f.pedido.append(b)
    }

    func fechaFrase() { abre() }
    func contexto(_ p: [String]) { palavras.withLock { $0 = p } }   // vale da próxima frase em diante

    func desliga() {
        let f = atual.withLockUnchecked { a in
            defer { a = nil }
            return a
        }
        f?.tarefa?.cancel()
    }
}

/// Converte um pedaço de som para outro formato, guardando o conversor entre um pedaço e o outro.
enum Conversa {
    private final class Vez { var dada = false }

    static func converte(_ b: AVAudioPCMBuffer, para formato: AVAudioFormat, _ conversor: inout AVAudioConverter?) -> AVAudioPCMBuffer? {
        guard b.frameLength > 0, b.format.sampleRate > 0 else { return nil }
        if conversor?.inputFormat != b.format { conversor = AVAudioConverter(from: b.format, to: formato) }
        let cabe = AVAudioFrameCount(Double(b.frameLength) * formato.sampleRate / b.format.sampleRate) + 64
        guard let c = conversor, let s = AVAudioPCMBuffer(pcmFormat: formato, frameCapacity: cabe) else { return nil }
        let vez = Vez()
        var erro: NSError?
        c.convert(to: s, error: &erro) { _, estado in
            if vez.dada { estado.pointee = .noDataNow; return nil }
            vez.dada = true
            estado.pointee = .haveData
            return b
        }
        return erro == nil && s.frameLength > 0 ? s : nil
    }
}
