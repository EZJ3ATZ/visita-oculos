// Prova do ouvido fora do iPhone, no Mac do Actions: o mesmo som lido direto pela Apple e pelo caminho do app.
import AVFoundation
import Speech
import os

@available(macOS 26, *)
func texto(_ t: DictationTranscriber, _ tudo: Bool) -> Task<String, Error> {
    Task {
        var s = ""
        for try await r in t.results {
            let x = String(r.text.characters)
            if tudo { print("      \(r.isFinal ? "FINAL" : "parcial") \(String(format: "%.2f-%.2f", r.range.start.seconds, r.range.end.seconds)) \(x)") }
            if r.isFinal { s += "|" + x }
        }
        return s
    }
}

@available(macOS 26, *)
func doArquivo(_ f: String, _ t: DictationTranscriber, _ tudo: Bool = false) async throws -> String {
    try await AssetInventory.assetInstallationRequest(supporting: [t])?.downloadAndInstall()
    let a = SpeechAnalyzer(modules: [t]), r = texto(t, tudo)
    if let fim = try await a.analyzeSequence(from: AVAudioFile(forReading: URL(fileURLWithPath: f))) { try await a.finalizeAndFinish(through: fim) }
    return try await r.value
}

/// O caminho do app inteiro: a classe Ouvido, com a página perguntando a cada meio segundo.
@available(macOS 26, *)
@MainActor func aoVivo(_ f: String) async throws -> String {
    let o = Ouvido()
    _ = o.vocabulario(["Vans", "rolê", "delay"])
    _ = o.tira()
    for _ in 0..<600 where o.estado != "ouvindo" { try await Task.sleep(for: .milliseconds(100)); _ = o.tira() }
    let a = try AVAudioFile(forReading: URL(fileURLWithPath: f)), t0 = Date()
    var fora = "", visto = "", silencio = 0, vez = Date()
    while a.framePosition < a.length || silencio < 260 {
        let b = AVAudioPCMBuffer(pcmFormat: a.processingFormat, frameCapacity: 2048)!
        if a.framePosition < a.length { try a.read(into: b, frameCount: 2048) }
        else { b.frameLength = 2048; memset(b.floatChannelData![0], 0, 8192); silencio += 1 }   // microfone aberto, ninguém falando
        o.entrada.withLock { $0 }?.recebe(b)
        try await Task.sleep(for: .seconds(Double(b.frameLength) / a.processingFormat.sampleRate))
        guard Date().timeIntervalSince(vez) > 0.5 else { continue }
        vez = Date()
        let r = o.tira(), t = String(format: "%.1f", Date().timeIntervalSince(t0))
        for x in r.falas {
            fora += "|" + x.texto
            print("      \(t)s FALA \(x.id) \(String(format: "%.1f-%.1f", x.inicio - t0.timeIntervalSince1970, x.fim - t0.timeIntervalSince1970)) \(x.confianca.map { String(format: "%.2f", $0) } ?? "sem") \(x.texto)")
        }
        if let p = r.parcial?.texto, p != visto { visto = p; print("      \(t)s parcial \(p)") }
    }
    return "\(o.motor) \(o.estado) \(fora)"
}

@main struct Prova {
    static func main() async {
        guard #available(macOS 26, *) else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        let l = Locale(identifier: "pt-BR")
        for f in CommandLine.arguments.dropFirst() {
            print("== \(f)")
            func e(_ n: String, _ o: () async throws -> String) async { do { print("  [\(n)]", try await o()) } catch { print("  [\(n)] ERRO \(error)") } }
            await e("arquivo") { try await doArquivo(f, DictationTranscriber(locale: l, contentHints: [], transcriptionOptions: [.punctuation], reportingOptions: [.volatileResults], attributeOptions: [.audioTimeRange, .transcriptionConfidence])) }
            await e("app") { try await aoVivo(f) }
        }
    }
}
