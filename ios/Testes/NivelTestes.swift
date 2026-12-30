import XCTest

final class NivelTestes: XCTestCase {
    private let taxa = 48_000.0

    private func tom(_ f: Double, _ amplitude: Double, _ segundos: Double) -> [Float] {
        (0..<Int(segundos * taxa)).map { Float(amplitude * sin(2 * Double.pi * f * Double($0) / taxa)) }
    }

    private func mede(_ a: [Float], pedaco: Int = 4096) -> Nivel.Medida? {
        let n = Nivel(taxa: taxa)
        for i in stride(from: 0, to: a.count, by: pedaco) {
            Array(a[i..<min(i + pedaco, a.count)]).withUnsafeBufferPointer { n.junta($0) }
        }
        return n.medida()
    }

    /// Nível que um tom puro teria sem ponderação
    private func puro(_ amplitude: Double) -> Double { 20 * log10(amplitude / 2.0.squareRoot()) + Nivel.base }

    func testCurvaA() throws {
        // valores da tabela da IEC 61672-1; a folga cobre o desvio do filtro digital nos agudos
        for (f, a, folga) in [(63.0, -26.2, 0.2), (125, -16.1, 0.2), (250, -8.6, 0.2), (500, -3.2, 0.2), (1000, 0, 0.05), (2000, 1.2, 0.2), (4000, 1.0, 0.2), (8000, -1.1, 0.7)] {
            let m = try XCTUnwrap(mede(tom(f, 0.1, 4)))
            XCTAssertEqual(m.leq - puro(0.1), a, accuracy: folga, "\(f) Hz")
        }
    }

    func testNoventaEQuatroDecibeis() throws {
        // a referência da Apple: 94 dB em 1 kHz chegam ao iPhone como -23,3 dB digitais
        let m = try XCTUnwrap(mede(tom(1000, pow(10, -23.3 / 20) * 2.0.squareRoot(), 11)))
        XCTAssertEqual(m.leq, 94, accuracy: 0.05)
        XCTAssertEqual(m.max, 94, accuracy: 0.1)
        XCTAssertEqual(m.min, 94, accuracy: 0.1)
        XCTAssertEqual(m.segundos, 10, accuracy: 0.01)
        XCTAssertFalse(m.saturou)
    }

    func testLeqDeDoisNiveis() throws {
        // 1 s de preparo + 10 s fortes + 10 s com 20 dB a menos: a energia média cai 2,97 dB
        let m = try XCTUnwrap(mede(tom(1000, 0.1, 11) + tom(1000, 0.01, 10)))
        XCTAssertEqual(m.leq, puro(0.1) - 2.97, accuracy: 0.05)
        XCTAssertEqual(m.max, puro(0.1), accuracy: 0.1)
        XCTAssertEqual(m.min, puro(0.01), accuracy: 0.1)
    }

    func testRespostaLenta() throws {
        // estouro de 1 s em silêncio quase total: a resposta lenta chega a 1 - 1/e da energia, 2,0 dB abaixo
        let m = try XCTUnwrap(mede(tom(1000, 0.0001, 3) + tom(1000, 0.1, 1) + tom(1000, 0.0001, 2)))
        XCTAssertEqual(m.max, puro(0.1) - 2.0, accuracy: 0.1)
    }

    func testTamanhoDoPedacoNaoMudaNada() throws {
        let a = tom(440, 0.2, 3)
        XCTAssertEqual(try XCTUnwrap(mede(a)).leq, try XCTUnwrap(mede(a, pedaco: 333)).leq, accuracy: 1e-9)
    }

    func testSaturouESilencio() throws {
        XCTAssertTrue(try XCTUnwrap(mede(tom(1000, 3, 3).map { max(-1, min(1, $0)) })).saturou)
        XCTAssertNil(mede([Float](repeating: 0, count: 144_000)))
        XCTAssertNil(mede(tom(1000, 0.1, 0.5)))
    }
}
