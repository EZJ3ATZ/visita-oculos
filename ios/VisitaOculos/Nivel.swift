import AVFoundation

/// Curva A da IEC 61672-1 em três filtros digitais (transformada bilinear), com 0 dB em 1 kHz.
/// Em 48 kHz o desvio da curva é de 0,1 dB até 4 kHz, 0,5 dB em 8 kHz e 2,7 dB em 12,5 kHz, sempre para menos.
struct FiltroA {
    private struct Secao {
        let b0, b1, b2, a1, a2: Double
        var x1 = 0.0, x2 = 0.0

        mutating func passa(_ x: Double) -> Double {
            let y = b0 * x + x1
            x1 = b1 * x - a1 * y + x2
            x2 = b2 * x - a2 * y
            return y
        }

        func ganho2(_ w: Double) -> Double {
            func m(_ p: Double, _ q: Double, _ r: Double) -> Double {
                let re = p + q * cos(w) + r * cos(2 * w), im = q * sin(w) + r * sin(2 * w)
                return re * re + im * im
            }
            return m(b0, b1, b2) / m(1, a1, a2)
        }
    }

    private var secoes: [Secao]
    private let ganho: Double

    init(taxa: Double) {
        let k = 2 * taxa
        func par(_ f: Double, _ g: Double, altas: Bool) -> Secao {
            let a = 2 * Double.pi * f, b = 2 * Double.pi * g, d = (k + a) * (k + b)
            let n = altas ? (k * k, -2 * k * k, k * k) : (1, 2, 1)
            return Secao(b0: n.0 / d, b1: n.1 / d, b2: n.2 / d, a1: 2 * (a * b - k * k) / d, a2: (k - a) * (k - b) / d)
        }
        let s = [par(20.598997, 20.598997, altas: true), par(107.65265, 737.86223, altas: true), par(12194.217, 12194.217, altas: false)]
        secoes = s
        ganho = 1 / s.reduce(1.0) { $0 * $1.ganho2(2 * Double.pi * 1000 / taxa) }.squareRoot()
    }

    mutating func passa(_ x: Double) -> Double {
        var y = x * ganho
        for i in secoes.indices { y = secoes[i].passa(y) }
        return y
    }
}

/// Nível de ruído ponderado em A, com resposta lenta (1 s), a que a NR-15 pede para ruído contínuo.
/// É triagem: microfone de telefone não substitui medidor calibrado.
final class Nivel: @unchecked Sendable {
    /// dB que somam ao valor digital (RMS 1,0 = 0 dB) para virar nível de pressão sonora.
    /// Fonte: ResearchKit, da Apple, arquivo splMeter_sensitivity_offset.plist: no iPhone, 94 dB dão -23,3 dB digitais.
    static let base = 94 + 23.3

    struct Medida { let leq, max, min, segundos: Double; let saturou: Bool }

    private let trava = NSLock()
    private let taxa: Double
    private var filtro: FiltroA
    private var lidas = 0, contadas = 0
    private var soma = 0.0, semente = 0.0, lenta = 0.0, maior = 0.0, menor = Double.infinity
    private var pico: Float = 0

    init(taxa: Double) { self.taxa = taxa; filtro = FiltroA(taxa: taxa) }

    func escuta(_ no: AVAudioInputNode) {
        no.installTap(onBus: 0, bufferSize: 4096, format: nil) { [self] b, _ in
            guard let p = b.floatChannelData else { return }
            junta(UnsafeBufferPointer(start: p[0], count: Int(b.frameLength)))
        }
    }

    func junta(_ amostras: UnsafeBufferPointer<Float>) {
        trava.lock()
        defer { trava.unlock() }
        let meio = Int(taxa / 2), passo = 1 - exp(-1 / taxa)
        for x in amostras {
            let y = filtro.passa(Double(x)), e = y * y
            lidas += 1
            if lidas <= meio { continue }                       // o microfone acabou de abrir: estalo não conta
            if lidas <= 2 * meio {                              // ponto de partida da resposta lenta
                semente += e
                if lidas == 2 * meio { lenta = semente / Double(meio) }
                continue
            }
            contadas += 1
            soma += e
            lenta += (e - lenta) * passo
            maior = Swift.max(maior, lenta)
            menor = Swift.min(menor, lenta)
            pico = Swift.max(pico, abs(x))
        }
    }

    var segundos: Double { trava.withLock { Double(contadas) / taxa } }

    /// Sem ajuste nenhum. nil quando o microfone não mandou som.
    func medida() -> Medida? {
        trava.lock()
        defer { trava.unlock() }
        guard contadas > 0, soma > 0, menor > 0 else { return nil }
        let db = { (e: Double) in 10 * log10(e) + Self.base }
        return Medida(leq: db(soma / Double(contadas)), max: db(maior), min: db(menor), segundos: Double(contadas) / taxa, saturou: pico >= 0.99)
    }
}
