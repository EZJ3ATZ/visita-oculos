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
        let s = AVAudioSession.sharedInstance()
        do {
            if s.category != .playAndRecord {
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
        if ligado, motor?.isRunning != true { abre() }
        return fita.tira().base64EncodedString()
    }

    /// Volta quando acabou de falar ou quando foi calado.
    func toca(_ mp3: Data) async {
        cala()
        guard let t = try? AVAudioPlayer(data: mp3) else { return }
        t.delegate = self
        tocador = t
        guard t.play() else { tocador = nil; return }
        await withCheckedContinuation { fim = $0 }
    }

    func cala() {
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
        leitor.speak(u)
    }
}
