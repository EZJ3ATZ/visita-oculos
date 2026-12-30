import MWDATCamera
import MWDATCore
import UIKit

/// Liga o óculos, mantém a imagem ao vivo e religa sozinho quando cai.
@MainActor
final class Oculos: ObservableObject {
    static var pronto = false

    /// O que a tela mostra enquanto não há imagem
    private(set) var texto = "Óculos parado"
    var mostra: ((CGImage?) -> Void)?

    private var ativo = false
    private var volta: Task<Void, Never>?
    private var sessao: DeviceSession?
    private var camera: MWDATCamera.Camera?
    private var estado: StreamState = .stopped
    private var ultima: Quadro?
    private var quando = Date.distantPast
    private var erro: String?
    /// 504 x 896 no começo: menor atraso. A página pede a de 720 x 1280 quando quiser.
    private var querAlta = false
    private(set) var alta = false
    private var trocar = false
    private var abrindo = false   // até a câmera nova dizer qual resolução ficou
    /// Taxas que a Meta aceita: 2, 7, 15, 24 e 30. Com 15 a tela anda bem; com 7 sobra mais Bluetooth para cada quadro.
    /// O kit não diz quanta banda há: o sinal é o tamanho real que chega. A taxa pedida pela página vale mais que a daqui.
    static let taxas = [7, 15, 24, 30]
    private var querQps = 15
    private var paginaMandou = false
    private var aperto = Aperto()
    /// iPhone quente: 7 quadros por segundo e resolução média, até esfriar por um minuto
    private(set) var economia = false
    private var frio = 0
    var qps: Int { economia ? 7 : querQps }
    /// Tamanho do quadro como veio do óculos, que baixa sozinho quando falta banda
    private(set) var real = CGSize.zero
    private(set) var diario: [(id: Int, hora: Date, texto: String)] = []
    private var idDiario = 0
    private var fazendo = false
    /// O som está trocando de microfone: não abrir câmera agora. A Meta pede o áudio firme antes do vídeo.
    var somOcupado = false
    // foto pedida ao óculos: ele atende uma por vez e não diz de qual pedido é
    private var vezFoto = 0
    private var fotoNoAr: Int?
    private var foto: (vez: Int, dado: Data)?
    private var colhendo = 0
    private var melhorQuadro: Quadro?
    private let fichasSessao = ListenerTokenBag()
    private let fichasVideo = ListenerTokenBag()

    // MARK: ligar e desligar

    func liga() {
        guard !ativo else { return }
        ativo = true
        UIApplication.shared.isIdleTimerDisabled = true
        volta = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.ativo else { return }
                _ = await self.espera(120) { !self.somOcupado }
                self.erro = nil
                await self.umaVez()
                self.solta()
                guard self.ativo, !Task.isCancelled else { return }
                if let e = self.erro { self.texto = e; self.anota(e) }
                try? await Task.sleep(for: .seconds(4))   // a Meta pede pausa entre uma sessão e outra
            }
        }
    }

    func desliga() {
        ativo = false
        volta?.cancel()
        volta = nil
        solta()
        querAlta = false
        querQps = 15
        paginaMandou = false
        aperto = Aperto()
        alta = false
        texto = "Óculos parado"
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func solta() {
        fichasVideo.clear()
        fichasSessao.clear()
        camera?.stop()
        camera = nil
        sessao?.stop()
        sessao = nil
        estado = .stopped
        ultima = nil
        fotoNoAr = nil
        mostra?(nil)
    }

    func voltouDoMetaAI(_ u: URL) async {
        guard Self.pronto else { return }
        do { _ = try await Wearables.shared.handleUrl(u) } catch { erro = "O Meta AI não liberou: \(error.localizedDescription)" }
    }

    // MARK: uma tentativa, do registro até a imagem cair

    private func umaVez() async {
        guard Self.pronto else { erro = "O óculos não funciona nesta instalação"; return }
        let w = Wearables.shared
        if w.registrationState != .registered {
            texto = "Libere este app no Meta AI"
            do { try await w.startRegistration() } catch { erro = "Meta AI: \(error.localizedDescription)"; return }
            guard await espera(120, { w.registrationState == .registered }) else { erro = "Falta liberar este app no Meta AI"; return }
        }
        do {
            if try await w.checkPermissionStatus(.camera) != .granted {
                texto = "Libere a câmera no Meta AI"
                guard try await w.requestPermission(.camera) == .granted else { erro = "A câmera do óculos não foi liberada no Meta AI"; return }
            }
        } catch { erro = "Permissão da câmera: \(error.localizedDescription)"; return }

        texto = "Procurando o óculos"
        guard await espera(15, { !w.devices.isEmpty }), let id = melhor(w) else { erro = "Óculos não encontrado. Abra as hastes e ponha no rosto"; return }
        do {
            let s = try w.createSession(deviceSelector: SpecificDeviceSelector(device: id))
            sessao = s
            s.errorPublisher.listen { [weak self] e in Task { @MainActor in self?.erro = e.localizedDescription } }.store(in: fichasSessao)
            try s.start()
            texto = "Ligando o óculos"
            guard await espera(20, { s.state == .started || s.state == .stopped }), s.state == .started else {
                erro = erro ?? "O óculos não respondeu. Ponha no rosto e deixe perto do iPhone"; return
            }
            repeat {
                trocar = false
                guard try await abreCamera(s) else { return }
                // imagem no ar: fica aqui até cair, alguém parar ou a página trocar a resolução
                var parado = 0
                while ativo, !Task.isCancelled, !trocar, s.state != .stopped, parado < 8 {
                    if estado == .paused { texto = "Óculos em pausa. Toque uma vez na haste" }
                    else { parado = Date().timeIntervalSince(quando) > 1.5 ? (somOcupado ? 5 : parado + 1) : 0 }
                    if Date().timeIntervalSince(quando) > 2 { ultima = nil }
                    olhaOCalor()
                    if !paginaMandou, temImagem { olhaABanda() }
                    for _ in 0..<10 where !trocar { try? await Task.sleep(for: .milliseconds(100)) }
                }
                if trocar { await fechaCamera() }
            } while trocar && ativo && s.state == .started
            erro = erro ?? "A imagem do óculos caiu. Ligando de novo"
        } catch { erro = error.localizedDescription }
    }

    private func olhaOCalor() {
        if !economia {
            guard Calor.quente else { return }
            economia = true
            anota("iPhone \(Calor.nome): 7 quadros por segundo e resolução média")
        } else {
            frio = Calor.quente ? 0 : frio + 1
            guard frio >= 60 else { return }
            economia = false
            anota("iPhone esfriou")
        }
        frio = 0
        trocar = querAlta || querQps > 7   // sem isso a câmera já está no mínimo: não apaga a imagem à toa
    }

    private func olhaABanda() {
        guard aperto.cai(largura: real.width, qps: qps, agora: Date()) else { return }
        querQps = 7
        anota("Imagem pequena por mais de 5 s: baixei para 7 quadros por segundo")
        trocar = true
    }

    private func anota(_ t: String) {
        idDiario += 1
        diario.append((idDiario, Date(), t))
        if diario.count > 300 { diario.removeFirst() }
    }

    /// Sem banda, o óculos baixa primeiro a resolução em um degrau (504 x 896 vira 360 x 640) e só depois a taxa, até 15.
    /// Por isso pedir poucos quadros: a Meta diz que taxa menor dá imagem melhor, com menos compressão em cada um.
    private func abreCamera(_ s: DeviceSession) async throws -> Bool {
        texto = "Ligando a câmera do óculos"
        abrindo = true
        defer { abrindo = false }
        if Calor.quente { economia = true }
        for r in querAlta && !economia ? [StreamingResolution.high, .medium] : [.medium] {
            _ = await espera(120) { !self.somOcupado }
            erro = nil
            guard let c = try s.addCamera(config: StreamConfiguration(videoCodec: .raw, resolution: r, frameRate: UInt(qps))) else {
                erro = "A câmera do óculos está ocupada"; return false
            }
            camera = c
            escuta(c)
            c.stream.start()
            _ = await espera(r == .high ? 10 : 25) { self.ultima != nil || self.erro != nil }
            if ultima != nil {
                alta = r == .high
                anota("Câmera aberta: pedido \(r.videoFrameSize.width)x\(r.videoFrameSize.height) a \(qps) por segundo")
                return true
            }
            guard r == .high, ativo, s.state == .started else { break }
            await fechaCamera()
            querAlta = false
        }
        erro = erro ?? "A câmera do óculos não abriu"
        return false
    }

    /// Câmera parada não religa: precisa de outra. A última imagem fica na tela enquanto isso.
    private func fechaCamera() async {
        guard let c = camera else { return }
        fichasVideo.clear()
        camera = nil
        ultima = nil
        fotoNoAr = nil
        c.stop()
        _ = await espera(5) { c.state == .stopped }
    }

    private func melhor(_ w: any WearablesInterface) -> DeviceIdentifier? {
        w.devices.first { w.deviceForIdentifier($0)?.linkState == .connected } ?? w.devices.first
    }

    private func escuta(_ c: MWDATCamera.Camera) {
        let s = c.stream
        s.statePublisher.listen { [weak self] e in Task { @MainActor in if self?.camera === c { self?.estado = e } } }.store(in: fichasVideo)
        s.errorPublisher.listen { [weak self] e in
            Task { @MainActor in
                guard let self, self.camera === c else { return }
                if e == .photoCaptureFailed { self.fotoNoAr = nil } else { self.erro = e.localizedDescription }
            }
        }.store(in: fichasVideo)
        s.photoDataPublisher.listen { [weak self] f in
            Task { @MainActor in
                guard let self, self.camera === c, let v = self.fotoNoAr else { return }
                self.foto = (v, f.data)
                self.fotoNoAr = nil
            }
        }.store(in: fichasVideo)
        let esteira = Esteira { [weak self] q in
            guard let self, self.camera === c else { return }
            self.ultima = q
            self.quando = Date()
            let tam = CGSize(width: q.im.width, height: q.im.height)
            if tam != self.real {
                self.anota("Imagem do óculos: \(self.real == .zero ? "" : "de \(Int(self.real.width))x\(Int(self.real.height)) para ")\(q.im.width)x\(q.im.height)")
                self.real = tam
            }
            if self.colhendo > 0 { self.colhe(q) }
            self.mostra?(q.im)
        }
        s.videoFramePublisher.listen { esteira.chega($0.sampleBuffer) }.store(in: fichasVideo)
    }

    /// Fica com o maior e, entre os de mesmo tamanho, com o mais nítido
    private func colhe(_ q: Quadro) {
        if let m = melhorQuadro, (m.im.width, m.nota) >= (q.im.width, q.nota) { return }
        melhorQuadro = q
    }

    private func espera(_ s: Double, _ ok: () -> Bool) async -> Bool {
        let fim = Date().addingTimeInterval(s)
        while Date() < fim, ativo, !Task.isCancelled {
            if ok() { return true }
            try? await Task.sleep(for: .milliseconds(150))
        }
        return ok()
    }

    // MARK: o que a página pede

    var temImagem: Bool { ultima != nil && Date().timeIntervalSince(quando) < 2 }

    /// Um JPEG por vez: quem pede no meio espera a vez e leva o quadro mais novo daquela hora.
    func quadro(lado: Double, qualidade: Double) async -> (jpeg: String, tam: CGSize, q: Quadro)? {
        while fazendo { try? await Task.sleep(for: .milliseconds(10)) }
        guard let q = ultima else { return nil }
        let r = await faz { Imagem.jpeg(UIImage(cgImage: q.im), lado: lado, qualidade: qualidade) }
        return (r.0, r.1, q)
    }

    private func faz(_ o: @escaping @Sendable () -> (String, CGSize)) async -> (String, CGSize) {
        while fazendo { try? await Task.sleep(for: .milliseconds(10)) }
        fazendo = true
        defer { fazendo = false }
        return await Task.detached(priority: .userInitiated, operation: o).value
    }

    /// Troca a resolução com a sessão aberta. Volta quando a imagem voltou; se a alta não ligar, fica na média.
    func camera(alta quer: Bool?, qps taxa: Int?) async -> Bool {
        let (a, q) = (quer ?? querAlta, taxa ?? querQps)
        if taxa != nil { paginaMandou = true }
        if a != querAlta || q != querQps {
            querAlta = a
            querQps = q
            if economia { return temImagem }                   // vale quando esfriar
            guard ativo, camera != nil else { return false }   // ainda ligando: vale quando a câmera abrir
            trocar = true
        }
        guard ativo else { return false }
        return await espera(30) { self.temImagem && !self.trocar && !self.abrindo }
    }

    /// Foto tirada com o vídeo no ar. Sem ela em 4 segundos, o melhor quadro do vídeo desde o pedido.
    /// A foto de 12 megapixels do kit (Camera.photo) não serve aqui: exige parar o vídeo.
    func tiraFoto() async -> (jpeg: String, tam: CGSize, reserva: Bool)? {
        let fim = Date().addingTimeInterval(4)
        if colhendo == 0 { melhorQuadro = nil }
        colhendo += 1
        defer { colhendo -= 1; if colhendo == 0 { melhorQuadro = nil } }
        if let u = ultima { colhe(u) }
        while fotoNoAr != nil, Date() < fim { try? await Task.sleep(for: .milliseconds(40)) }   // a de antes, atrasada
        if fotoNoAr == nil, Date() < fim, let c = camera, ultima != nil {
            vezFoto += 1
            let minha = vezFoto
            fotoNoAr = minha
            if !c.stream.capturePhoto(format: .jpeg) { fotoNoAr = nil }
            while fotoNoAr == minha, Date() < fim { try? await Task.sleep(for: .milliseconds(40)) }
            if let f = foto, f.vez == minha {
                foto = nil
                if let (j, t) = await Task.detached(priority: .userInitiated, operation: { Imagem.emPe(f.dado) }).value,
                   Int(t.width * t.height) >= (melhorQuadro.map { $0.im.width * $0.im.height } ?? 0) { return (j, t, false) }
            }
        }
        guard let q = melhorQuadro else { return nil }
        let (j, t) = await faz { Imagem.jpeg(UIImage(cgImage: q.im), lado: 4096, qualidade: 0.92) }
        return (j, t, true)
    }
}

enum Calor {
    static var estado: ProcessInfo.ThermalState {
        #if DEBUG
        if let c = UserDefaults.standard.object(forKey: "calor"), let n = Int("\(c)"), let e = ProcessInfo.ThermalState(rawValue: n) { return e }
        #endif
        return ProcessInfo.processInfo.thermalState
    }

    static var quente: Bool { estado == .serious || estado == .critical }

    static var nome: String {
        switch estado {
        case .nominal: "normal"
        case .fair: "morno"
        case .serious: "quente"
        case .critical: "critico"
        @unknown default: "normal"
        }
    }
}
