import AVFoundation
import MWDATCamera
import MWDATCore
import UIKit

/// Liga o óculos, mantém a imagem ao vivo e religa sozinho quando cai.
@MainActor
final class Oculos: ObservableObject {
    static var pronto = false

    /// O que a tela mostra enquanto não há imagem
    private(set) var texto = "Óculos parado"
    var mostra: ((UIImage?) -> Void)?

    private var ativo = false
    private var volta: Task<Void, Never>?
    private var sessao: DeviceSession?
    private var camera: MWDATCamera.Camera?
    private var estado: StreamState = .stopped
    private var ultima: UIImage?
    private var quando = Date.distantPast
    private var erro: String?
    private let fichasSessao = ListenerTokenBag()
    private let fichasVideo = ListenerTokenBag()
    private let voz = AVSpeechSynthesizer()

    // MARK: ligar e desligar

    func liga() {
        guard !ativo else { return }
        ativo = true
        UIApplication.shared.isIdleTimerDisabled = true
        volta = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.ativo else { return }
                self.erro = nil
                await self.umaVez()
                self.solta()
                guard self.ativo, !Task.isCancelled else { return }
                if let e = self.erro { self.texto = e }
                try? await Task.sleep(for: .seconds(4))   // a Meta pede pausa entre uma sessão e outra
            }
        }
    }

    func desliga() {
        ativo = false
        volta?.cancel()
        volta = nil
        solta()
        voz.stopSpeaking(at: .immediate)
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
            guard let c = try s.addCamera(config: StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 24)) else {
                erro = "A câmera do óculos está ocupada"; return
            }
            camera = c
            escuta(c.stream)
            texto = "Ligando a câmera do óculos"
            c.stream.start()
            guard await espera(25, { self.ultima != nil || self.erro != nil }), ultima != nil else { erro = erro ?? "A câmera do óculos não abriu"; return }
            // imagem no ar: fica aqui até cair ou alguém parar
            var parado = 0
            while ativo, !Task.isCancelled, s.state != .stopped, parado < 8 {
                if estado == .paused { texto = "Óculos em pausa. Toque uma vez na haste" }
                else { parado = Date().timeIntervalSince(quando) > 1.5 ? parado + 1 : 0 }
                if Date().timeIntervalSince(quando) > 2 { ultima = nil }
                try? await Task.sleep(for: .seconds(1))
            }
            erro = erro ?? "A imagem do óculos caiu. Ligando de novo"
        } catch { erro = error.localizedDescription }
    }

    private func melhor(_ w: any WearablesInterface) -> DeviceIdentifier? {
        w.devices.first { w.deviceForIdentifier($0)?.linkState == .connected } ?? w.devices.first
    }

    private func escuta(_ s: MWDATCamera.Stream) {
        s.statePublisher.listen { [weak self] e in Task { @MainActor in self?.estado = e } }.store(in: fichasVideo)
        s.errorPublisher.listen { [weak self] e in Task { @MainActor in self?.erro = e.localizedDescription } }.store(in: fichasVideo)
        s.videoFramePublisher.listen { [weak self] q in
            guard let im = q.makeUIImage() else { return }
            Task { @MainActor in
                guard let self, self.camera != nil else { return }
                self.ultima = im
                self.quando = Date()
                self.mostra?(im)
            }
        }.store(in: fichasVideo)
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

    func quadro() async -> (String, CGSize)? {
        guard let im = ultima else { return nil }
        return await Task.detached(priority: .userInitiated) {
            let e = min(1, 896 / max(im.size.width, im.size.height))
            let tam = CGSize(width: (im.size.width * e).rounded(), height: (im.size.height * e).rounded())
            let f = UIGraphicsImageRendererFormat()
            f.scale = 1
            f.opaque = true
            let d = UIGraphicsImageRenderer(size: tam, format: f).jpegData(withCompressionQuality: 0.7) { _ in im.draw(in: CGRect(origin: .zero, size: tam)) }
            return (d.base64EncodedString(), tam)
        }.value
    }

    func fala(_ t: String) {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .voicePrompt, options: [.duckOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        let u = AVSpeechUtterance(string: t)
        u.voice = AVSpeechSynthesisVoice(language: "pt-BR")
        voz.speak(u)
    }
}
