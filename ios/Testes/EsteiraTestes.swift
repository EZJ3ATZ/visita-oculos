import AVFoundation
import XCTest

@MainActor
final class EsteiraTestes: XCTestCase {
    private var vistos: [Quadro] = []

    private nonisolated func quadro(_ i: Int) -> CMSampleBuffer {
        var p: CVPixelBuffer?
        let a = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(nil, 504, 896, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, a, &p)
        var f: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: p!, formatDescriptionOut: &f)
        // relógio próprio, longe do relógio do iPhone, como o do óculos
        var t = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(9_000_000 + i * 10), timescale: 1000), decodeTimeStamp: .invalid)
        var b: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: p!, formatDescription: f!, sampleTiming: &t, sampleBufferOut: &b)
        return b!
    }

    private func espera(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    /// O defeito: com a tela travada, os quadros faziam fila. Agora 100 quadros em 1 s de travada viram no máximo dois.
    func testTelaTravadaNaoFazFila() {
        let e = Esteira { self.vistos.append($0) }
        DispatchQueue.global().async { for i in 1...100 { e.chega(self.quadro(i)); usleep(10_000) } }
        Thread.sleep(forTimeInterval: 2.5)
        espera(1)
        XCTAssertLessThanOrEqual(vistos.count, 3)
        XCTAssertEqual(vistos.last?.hora ?? 0, 9_001_000, accuracy: 0.5, "o último mostrado tem de ser o mais novo")
        let n = vistos.count
        e.chega(quadro(400))
        espera(0.5)
        XCTAssertEqual(vistos.count, n + 1, "depois da travada, segue andando")
        XCTAssertLessThan(vistos.last?.app ?? 999, 200)
    }

    func testIdadeContaOAtrasoQueSeAcumula() {
        let e = Esteira { self.vistos.append($0) }
        for i in 0..<5 { e.chega(quadro(i * 10)); espera(0.1) }
        XCTAssertLessThan(vistos.last?.idade ?? 999, 200)
        espera(1)                       // o Bluetooth segurou: carimbo de 100 ms depois, chegada 1100 ms depois
        e.chega(quadro(50)); espera(0.2)
        XCTAssertEqual(vistos.last?.idade ?? 0, 1000, accuracy: 250)
        XCTAssertLessThan(vistos.last?.app ?? 999, 200)
    }

    func testCaiPara7SoUmaVezEDepoisDe5Segundos() {
        var a = Aperto()
        let t = { Date(timeIntervalSince1970: $0) }
        XCTAssertFalse(a.cai(largura: 360, qps: 15, agora: t(0)))
        XCTAssertFalse(a.cai(largura: 360, qps: 15, agora: t(4)))
        XCTAssertFalse(a.cai(largura: 504, qps: 15, agora: t(5)))     // melhorou: recomeça a conta
        XCTAssertFalse(a.cai(largura: 360, qps: 15, agora: t(6)))
        XCTAssertFalse(a.cai(largura: 360, qps: 15, agora: t(10)))
        XCTAssertTrue(a.cai(largura: 360, qps: 15, agora: t(12)))
        for i in 13..<60 { XCTAssertFalse(a.cai(largura: 360, qps: 15, agora: t(Double(i)))) }
        var b = Aperto()
        for i in 0..<20 { XCTAssertFalse(b.cai(largura: 360, qps: 7, agora: t(Double(i)))) }
    }
}
