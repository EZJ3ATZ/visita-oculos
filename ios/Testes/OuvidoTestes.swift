import AVFoundation
import XCTest

final class OuvidoTestes: XCTestCase {
    func testRelogioSegueOAparelhoMesmoComPausa() {
        var r = RelogioDoSom()
        for i in 1...10 { r.soma(0.1, agora: 1000 + Double(i) * 0.1) }      // 1 s seguido
        for i in 1...10 { r.soma(0.1, agora: 1030 + Double(i) * 0.1) }      // o microfone parou 29 s e voltou
        XCTAssertEqual(r.total, 2, accuracy: 1e-9)
        XCTAssertEqual(r.real(0.5), 1000.5, accuracy: 0.01)
        XCTAssertEqual(r.real(1.5), 1030.5, accuracy: 0.01)
    }

    @MainActor func testVocabularioSomaSemRepetirEParaEm100() {
        let o = Ouvido()
        XCTAssertEqual(o.vocabulario(["Coifa", " prensa ", "", "prensa"]), Ouvido.base.count + 1)
        XCTAssertEqual(o.vocabulario((0..<300).map { "palavra\($0)" }), 100)
        XCTAssertEqual(o.vocabulario([]), Ouvido.base.count)
    }

    func testPercebeQuandoOReconhecedorRecomeca() {
        let f = { (t: String) in Fala(texto: t, confianca: nil, inicio: 0, fim: 1) }
        XCTAssertTrue(Ouvido.recomecou(f("Está com"), f("Me mostra")))
        XCTAssertFalse(Ouvido.recomecou(f("Está com"), f("está com delay")))
        XCTAssertFalse(Ouvido.recomecou(f("Esc"), f("escaneia")))      // uma palavra só é correção, não recomeço
    }

    func testConversaoMantemADuracao() throws {
        let de = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let para = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        var c: AVAudioConverter?
        var n = 0
        for _ in 0..<50 {
            let b = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: de, frameCapacity: 4800))
            b.frameLength = 4800
            n += Int(Conversa.converte(b, para: para, &c)?.frameLength ?? 0)
        }
        XCTAssertEqual(Double(n) / 16_000, 5, accuracy: 0.02)
    }
}
