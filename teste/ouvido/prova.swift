// Prova do ouvido fora do iPhone: roda no Mac do Actions, com voz sintética, e mostra o que a Apple entendeu.
import AVFoundation
import Speech
import os

@available(macOS 26, *)
@MainActor func ouve(_ arquivo: String, _ palavras: [String]) async throws -> String {
    let ouvidas = OSAllocatedUnfairLock(initialState: [String]())
    guard let m = try await Analisador(palavras, { if case .final(let f) = $0 { ouvidas.withLock { $0.append("\(f.texto) [\(f.confianca.map { String(format: "%.2f", $0) } ?? "-")]") } } }, baixando: { print("baixando") }) else { return "SEM PORTUGUES" }
    let a = try AVAudioFile(forReading: URL(fileURLWithPath: arquivo))
    while a.framePosition < a.length {
        let b = AVAudioPCMBuffer(pcmFormat: a.processingFormat, frameCapacity: 2048)!
        try a.read(into: b, frameCount: 2048)
        m.recebe(b)
        try await Task.sleep(for: .seconds(Double(b.frameLength) / a.processingFormat.sampleRate))
    }
    try await Task.sleep(for: .seconds(1))
    m.fechaFrase()
    try await Task.sleep(for: .seconds(3))
    m.desliga()
    return ouvidas.withLock { $0.joined(separator: " | ") }
}

@available(macOS 26, *)
func geral(_ arquivo: String) async throws -> String {
    guard SpeechTranscriber.isAvailable, let l = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: "pt-BR")) else { return "NAO DISPONIVEL" }
    let t = SpeechTranscriber(locale: l, preset: .transcription)
    try await AssetInventory.assetInstallationRequest(supporting: [t])?.downloadAndInstall()
    let texto = Task { var s = ""; for try await r in t.results { s += String(r.text.characters) }; return s }
    let a = SpeechAnalyzer(modules: [t])
    if let fim = try await a.analyzeSequence(from: AVAudioFile(forReading: URL(fileURLWithPath: arquivo))) { try await a.finalizeAndFinish(through: fim) }
    return try await texto.value
}

@main struct Prova {
    static func main() async {
        guard #available(macOS 26, *) else { return print("Mac antigo") }
        print("idiomas do ditado:", await DictationTranscriber.supportedLocales.map(\.identifier).filter { $0.hasPrefix("pt") })
        for f in CommandLine.arguments.dropFirst() {
            for (nome, p) in [("ditado sem lista", [String]()), ("ditado com lista", Ouvido.base + ["Vans", "rolê", "delay"])] {
                do { print("\(f) \(nome):", try await ouve(f, p)) } catch { print("\(f) \(nome): ERRO \(error)") }
            }
            do { print("\(f) geral:", try await geral(f)) } catch { print("\(f) geral: ERRO \(error)") }
        }
    }
}
