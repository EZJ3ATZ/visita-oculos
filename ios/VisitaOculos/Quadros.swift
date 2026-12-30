import AVFoundation
import UIKit
import VideoToolbox
import os

/// Um quadro já pronto para a tela.
struct Quadro: @unchecked Sendable {
    let im: CGImage
    let nota: Double
    let hora: Double
    /// Milissegundos entre chegar ao iPhone e ser mostrado
    var app = 0.0
    /// Idade ao ser mostrado, contada do carimbo do óculos. O relógio dele não é o do iPhone: o zero é o quadro que
    /// chegou mais depressa desde que a câmera abriu. Mede o atraso que se acumula, não o mínimo fixo do Bluetooth.
    var idade = 0.0

    fileprivate let chegou: Double, base: Double

    fileprivate mutating func mostrado(_ agora: Double) {
        app = agora - chegou
        idade = max(app, agora - hora - base)
    }
}

/// Entre o óculos e a tela só existe um quadro esperando: o mais novo. Se a tela engasga, os do meio são descartados
/// e o atraso não se acumula. Converte fora da thread principal, um por vez, e só o que vai ser mostrado.
final class Esteira: @unchecked Sendable {
    private struct Estado {
        var novo: (b: CMSampleBuffer, hora: Double, chegou: Double, base: Double)?
        var andando = false
        var base = Double.infinity, folga = Double.nan
    }
    private let estado = OSAllocatedUnfairLock(uncheckedState: Estado())
    private let fila = DispatchQueue(label: "quadros", qos: .userInteractive)
    private let entrega: @MainActor @Sendable (Quadro) -> Void

    init(entrega: @escaping @MainActor @Sendable (Quadro) -> Void) { self.entrega = entrega }

    private static var agora: Double { CACurrentMediaTime() * 1000 }

    func chega(_ b: CMSampleBuffer) {
        let agora = Self.agora, t = CMSampleBufferGetPresentationTimeStamp(b)
        let hora = t.isNumeric ? t.seconds * 1000 : agora
        let comeca = estado.withLockUnchecked { e in
            let folga = agora - hora
            if abs(folga - e.folga) > 5000 { e.base = .infinity }   // o relógio do óculos recomeçou
            e.folga = folga
            e.base = min(e.base, folga)
            e.novo = (b, hora, agora, e.base)
            defer { e.andando = true }
            return !e.andando
        }
        if comeca { fila.async { self.anda() } }
    }

    private func anda() {
        let n = estado.withLockUnchecked { e in
            defer { e.novo = nil }
            if e.novo == nil { e.andando = false }
            return e.novo
        }
        guard let n else { return }
        guard let p = CMSampleBufferGetImageBuffer(n.b), let im = Imagem.converte(p) else { return fila.async { self.anda() } }
        let q = Quadro(im: im, nota: Imagem.nitidez(p), hora: n.hora, chegou: n.chegou, base: n.base)
        DispatchQueue.main.async {
            var q = q
            q.mostrado(Self.agora)
            self.entrega(q)
            self.fila.async { self.anda() }   // só pega outro depois que este foi para a tela
        }
    }
}

/// Falta de banda: o óculos passou a mandar 360 x 640. Depois de 5 s seguidos assim, vale pedir menos quadros,
/// uma vez só, porque trocar apaga a imagem por instantes.
struct Aperto {
    private var desde: Date?
    private(set) var usado = false

    mutating func cai(largura: Double, qps: Int, agora: Date) -> Bool {
        guard !usado, qps > 7, largura > 0, largura <= 360 else { desde = nil; return false }
        guard let d = desde else { desde = agora; return false }
        guard agora.timeIntervalSince(d) > 5 else { return false }
        usado = true
        return true
    }
}

enum Imagem {
    static func converte(_ p: CVPixelBuffer) -> CGImage? {
        var im: CGImage?
        VTCreateCGImageFromCVPixelBuffer(p, options: nil, imageOut: &im)
        return im
    }

    /// Só redesenha quando precisa diminuir ou virar; comprime uma vez só. Nunca aumenta.
    static func jpeg(_ im: UIImage, lado: Double, qualidade: Double) -> (String, CGSize) {
        let px = CGSize(width: im.size.width * im.scale, height: im.size.height * im.scale)
        let e = min(1, lado / max(px.width, px.height))
        if e == 1, im.imageOrientation == .up, im.cgImage != nil, let d = im.jpegData(compressionQuality: qualidade) { return (d.base64EncodedString(), px) }
        let tam = CGSize(width: (px.width * e).rounded(), height: (px.height * e).rounded())
        let f = UIGraphicsImageRendererFormat()
        f.scale = 1
        f.opaque = true
        f.preferredRange = .standard
        let d = UIGraphicsImageRenderer(size: tam, format: f).jpegData(withCompressionQuality: qualidade) {
            $0.cgContext.interpolationQuality = .high
            im.draw(in: CGRect(origin: .zero, size: tam))
        }
        return (d.base64EncodedString(), tam)
    }

    /// A foto do óculos pode vir deitada, com a posição certa só na etiqueta EXIF. Se já veio em pé, segue intacta.
    static func emPe(_ d: Data) -> (String, CGSize)? {
        guard let im = UIImage(data: d) else { return nil }
        if im.imageOrientation == .up, d.starts(with: [0xFF, 0xD8]) { return (d.base64EncodedString(), im.size) }
        return jpeg(im, lado: 8192, qualidade: 0.92)
    }

    /// Quanto a luz muda de um ponto para o vizinho: quadro tremido muda pouco
    static func nitidez(_ b: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard CVPixelBufferIsPlanar(b), let p = CVPixelBufferGetBaseAddressOfPlane(b, 0)?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        let w = CVPixelBufferGetWidthOfPlane(b, 0), h = CVPixelBufferGetHeightOfPlane(b, 0), linha = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        var soma = 0, n = 0
        for y in stride(from: 0, to: h - 1, by: 4) {
            for x in stride(from: 0, to: w - 1, by: 4) {
                let i = y * linha + x, c = Int(p[i]), dx = Int(p[i + 1]) - c, dy = Int(p[i + linha]) - c
                soma += dx * dx + dy * dy
                n += 1
            }
        }
        return n == 0 ? 0 : Double(soma) / Double(n)
    }
}
