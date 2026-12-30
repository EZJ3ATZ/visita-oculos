import AVFoundation

/// O som do microfone, em 16 mil amostras por segundo, esperando a página buscar.
final class Fita: @unchecked Sendable {
    private final class Vez { var dada = false }
    private let trava = NSLock()
    private var dados = Data()
    private var conversor: AVAudioConverter?
    private let formato = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!

    func escuta(_ no: AVAudioInputNode) {
        no.installTap(onBus: 0, bufferSize: 2048, format: nil) { [self] b, _ in junta(b) }
    }

    private func junta(_ b: AVAudioPCMBuffer) {
        guard b.frameLength > 0, b.format.sampleRate > 0 else { return }
        if conversor?.inputFormat != b.format { conversor = AVAudioConverter(from: b.format, to: formato) }
        let cabe = AVAudioFrameCount(Double(b.frameLength) * 16_000 / b.format.sampleRate) + 64
        guard let c = conversor, let s = AVAudioPCMBuffer(pcmFormat: formato, frameCapacity: cabe) else { return }
        let vez = Vez()
        var erro: NSError?
        c.convert(to: s, error: &erro) { _, estado in
            if vez.dada { estado.pointee = .noDataNow; return nil }
            vez.dada = true
            estado.pointee = .haveData
            return b
        }
        guard erro == nil, s.frameLength > 0, let p = s.int16ChannelData else { return }
        trava.lock()
        dados.append(Data(bytes: p[0], count: Int(s.frameLength) * 2))
        if dados.count > 256_000 { dados = Data(dados.suffix(256_000)) }   // no máximo 8 segundos guardados
        trava.unlock()
    }

    func tira() -> Data {
        trava.lock()
        defer { trava.unlock() }
        let d = dados
        dados = Data()
        return d
    }
}

/// Ouve pelo óculos e fala no óculos. Sem o óculos no Bluetooth, usa o próprio iPhone.
@MainActor
final class Som: NSObject, AVAudioPlayerDelegate {
    private var motor: AVAudioEngine?
    private let fita = Fita()
    private var tocador: AVAudioPlayer?
    private var fim: CheckedContinuation<Void, Never>?
    private let leitor = AVSpeechSynthesizer()
    private var ligado = false
    private(set) var aviso = ""
    private(set) var medindo = false
    private var vez = 0
    private var ultima: (leq: Double, quando: Date, saturou: Bool)?

    /// Precisa vir antes de abrir a câmera do óculos: trocar o áudio com o vídeo no ar derruba o vídeo.
    func liga() async {
        guard !ligado else { return }
        ligado = true
        if !(await AVAudioApplication.requestRecordPermission()) { aviso = "Libere o microfone em Ajustes, Visita Óculos" }
        let n = NotificationCenter.default
        for nome in [AVAudioSession.routeChangeNotification, AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification, .AVAudioEngineConfigurationChange] {
            n.addObserver(self, selector: #selector(mudou(_:)), name: nome, object: nil)
        }
        abre()
    }

    @objc nonisolated private func mudou(_ n: Notification) {
        let comecou = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue
        let troca = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
        if n.name == AVAudioSession.interruptionNotification, comecou { return }
        if n.name == AVAudioSession.routeChangeNotification, troca != .newDeviceAvailable, troca != .oldDeviceUnavailable { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            self.abre()
        }
    }

    private func abre() {
        guard !medindo else { return }
        let s = AVAudioSession.sharedInstance()
        do {
            if s.category != .playAndRecord || s.mode != .default || !s.categoryOptions.contains(.allowBluetoothHFP) {
                try s.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP])
            }
            try s.setActive(true)
            if let o = oculos(s), s.currentRoute.inputs.first?.uid != o.uid { try? s.setPreferredInput(o) }
        } catch { aviso = "Som: \(error.localizedDescription)"; return }
        motor?.inputNode.removeTap(onBus: 0)
        motor?.stop()
        guard s.isInputAvailable, AVAudioApplication.shared.recordPermission == .granted else { motor = nil; return }
        let m = AVAudioEngine()   // sempre um novo: o antigo guarda o formato do microfone anterior
        guard m.inputNode.outputFormat(forBus: 0).sampleRate > 0 else { motor = nil; aviso = "Sem microfone"; return }
        fita.escuta(m.inputNode)
        m.prepare()
        do { try m.start(); motor = m; aviso = "" } catch { motor = nil; aviso = "Microfone: \(error.localizedDescription)" }
    }

    private func oculos(_ s: AVAudioSession) -> AVAudioSessionPortDescription? {
        let b = (s.availableInputs ?? []).filter { $0.portType == .bluetoothHFP }
        return b.first { p in ["meta", "ray", "oakley", "adventure"].contains { p.portName.lowercased().contains($0) } } ?? b.first
    }

    var microfone: String { AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? "" }

    func pega() -> String {
        if ligado, !medindo, motor?.isRunning != true { abre() }
        return fita.tira().base64EncodedString()
    }

    /// Volta quando acabou de falar ou quando foi calado.
    func toca(_ mp3: Data) async {
        cala()
        guard await podeFalar(), let t = try? AVAudioPlayer(data: mp3) else { return }
        t.delegate = self
        tocador = t
        guard t.play() else { tocador = nil; return }
        await withCheckedContinuation { fim = $0 }
    }

    func cala() {
        vez += 1
        leitor.stopSpeaking(at: .immediate)
        tocador?.delegate = nil
        tocador?.stop()
        acabou()
    }

    private func acabou() {
        tocador = nil
        fim?.resume()
        fim = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ p: AVAudioPlayer, successfully ok: Bool) {
        let q = ObjectIdentifier(p)
        Task { @MainActor in if let t = self.tocador, ObjectIdentifier(t) == q { self.acabou() } }
    }

    /// Reserva, quando a voz do servidor não vem
    func fala(_ t: String) {
        let u = AVSpeechUtterance(string: t)
        u.voice = AVSpeechSynthesisVoice(language: "pt-BR")
        Task { if await podeFalar() { leitor.speak(u) } }
    }

    /// Voz no meio da medição entraria na conta do ruído: espera acabar. Falso se foi calada enquanto esperava.
    private func podeFalar() async -> Bool {
        let minha = vez
        while medindo { try? await Task.sleep(for: .milliseconds(100)) }
        return minha == vez
    }

    // MARK: ruído do ambiente

    struct Falha: Error { let texto: String }

    /// Mede pelo microfone do próprio iPhone: o do óculos chega por HFP, que isola a voz de quem usa e apaga o ambiente.
    /// Trocar de microfone derruba a ligação de voz do óculos por alguns segundos; aqui ela só volta a ser usada depois de firme.
    func mede(_ segundos: Double) async throws -> (medida: Nivel.Medida, mic: String) {
        guard !medindo else { throw Falha(texto: "medindo") }
        medindo = true
        guard await AVAudioApplication.requestRecordPermission() else {
            medindo = false
            throw Falha(texto: "Libere o microfone em Ajustes, Visita Óculos")
        }
        _ = await chega(8) { self.tocador == nil && !self.leitor.isSpeaking }
        cala()
        motor?.inputNode.removeTap(onBus: 0)
        motor?.stop()
        motor = nil
        let s = AVAudioSession.sharedInstance()
        let noOculos = s.currentRoute.inputs.first?.portType == .bluetoothHFP, taxa = s.preferredSampleRate
        let r: Result<(medida: Nivel.Medida, mic: String), Error>
        do { r = .success(try await pelaMao(s, segundos)) } catch { r = .failure(error) }
        try? s.setPreferredSampleRate(taxa)
        medindo = false
        if ligado {
            for _ in 0..<2 {
                abre()
                if !noOculos { break }
                if await chega(4, { s.currentRoute.inputs.first?.portType == .bluetoothHFP }) { break }
            }
        } else {
            try? s.setPreferredInput(nil)
            try? s.setActive(false, options: .notifyOthersOnDeactivation)
        }
        let m = try r.get()
        ultima = (m.medida.leq, Date(), m.medida.saturou)
        return m
    }

    private func pelaMao(_ s: AVAudioSession, _ segundos: Double) async throws -> (medida: Nivel.Medida, mic: String) {
        let noIPhone = { s.currentRoute.inputs.first?.portType == .builtInMic }
        // .measurement desliga o ganho automático e os filtros do iPhone
        try s.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP])
        try? s.setPreferredSampleRate(48_000)
        try s.setActive(true)
        guard let mic = s.availableInputs?.first(where: { $0.portType == .builtInMic }) else { throw Falha(texto: "Sem o microfone do iPhone") }
        try s.setPreferredInput(mic)
        if !(await chega(2, noIPhone)) {   // o óculos segurou a rota: tira o HFP do caminho
            try s.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            guard await chega(2, noIPhone) else { throw Falha(texto: "O iPhone não trocou para o microfone dele") }
        }
        try await Task.sleep(for: .milliseconds(300))
        let m = AVAudioEngine()
        let taxa = m.inputNode.outputFormat(forBus: 0).sampleRate
        guard taxa >= 44_100 else { throw Falha(texto: "O microfone do iPhone abriu em \(Int(taxa)) Hz, pouco para medir") }
        let n = Nivel(taxa: taxa)
        n.escuta(m.inputNode)
        defer { m.inputNode.removeTap(onBus: 0); m.stop() }
        m.prepare()
        try m.start()
        guard await chega(segundos + 4, { n.segundos >= segundos || !m.isRunning }), n.segundos >= segundos, noIPhone() else {
            throw Falha(texto: "A medição foi interrompida")
        }
        guard let medida = n.medida() else { throw Falha(texto: "O microfone do iPhone não mandou som") }
        return (medida, mic.portName)
    }

    private func chega(_ s: Double, _ ok: () -> Bool) async -> Bool {
        let fim = Date().addingTimeInterval(s)
        while Date() < fim {
            if ok() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return ok()
    }

    /// O que a pessoa leu num decibelímetro ao lado, na mesma hora da última medição, corrige as próximas neste aparelho.
    func compara(_ db: Double) throws {
        guard let u = ultima, Date().timeIntervalSince(u.quando) < 300 else { throw Falha(texto: "Meça o ruído antes, ao lado do decibelímetro") }
        guard !u.saturou else { throw Falha(texto: "A última medição passou do limite do microfone") }
        let a = db - u.leq
        guard abs(a) <= 15 else { throw Falha(texto: "Diferença grande demais entre os dois. Meça de novo") }
        Ajuste.db = a
    }
}

/// Guardado por modelo: a cópia de segurança restaurada em outro iPhone não leva o ajuste errado junto.
enum Ajuste {
    static let modelo: String = {
        if let m = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return m }
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }()

    static var db: Double? {
        get { UserDefaults.standard.object(forKey: "ajusteRuido.\(modelo)") as? Double }
        set { UserDefaults.standard.set(newValue, forKey: "ajusteRuido.\(modelo)") }
    }
}
