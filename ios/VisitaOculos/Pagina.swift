import SwiftUI
import WebKit

struct Pagina: UIViewRepresentable {
    let url: URL
    let oculos: Oculos
    @Binding var falhou: Bool

    func makeCoordinator() -> Ponte { Ponte(oculos: oculos, casa: url) { falhou = true } }

    func makeUIView(context: Context) -> UIView {
        let fundo = UIView()
        let video = UIView()
        video.layer.contentsGravity = .resizeAspectFill
        video.layer.masksToBounds = true
        fundo.addSubview(video)
        let c = WKWebViewConfiguration()
        c.allowsInlineMediaPlayback = true
        c.mediaTypesRequiringUserActionForPlayback = []
        c.websiteDataStore = .nonPersistent()
        c.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "oculos")
        let w = WKWebView(frame: .zero, configuration: c)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.scrollView.backgroundColor = .clear
        w.scrollView.isScrollEnabled = false
        w.scrollView.contentInsetAdjustmentBehavior = .never
        w.navigationDelegate = context.coordinator
        w.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        fundo.addSubview(w)
        context.coordinator.video = video
        oculos.mostra = { [weak video] im in
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            video?.layer.contents = im
            CATransaction.commit()
        }
        w.load(URLRequest(url: url, timeoutInterval: 20))
        return fundo
    }

    func updateUIView(_ v: UIView, context: Context) {}

    static func dismantleUIView(_ v: UIView, coordinator: Ponte) {
        for case let w as WKWebView in v.subviews { w.configuration.userContentController.removeAllScriptMessageHandlers() }
    }
}

/// Os pedidos da página: ligar, desligar, me dá a imagem de agora, fala isto no óculos, tira uma foto, mede o ruído.
/// A página e o app mudam em dias diferentes: ação nova entra aqui sem mexer no que as antigas respondem, e o app
/// antigo responde "desconhecido" ao que não conhece. A página pergunta por `versao` o que pode usar.
@MainActor
final class Ponte: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    private let oculos: Oculos
    private let som = Som()
    private let casa: URL
    private static let acoes = ["ligar", "desligar", "som", "tocar", "calar", "falar", "compartilhar", "lugar", "quadro", "camera", "foto", "ruido", "calibraruido", "ouvido", "vocabulario", "diario", "versao"]
    private let caiu: () -> Void
    weak var video: UIView?

    init(oculos: Oculos, casa: URL, caiu: @escaping () -> Void) { self.oculos = oculos; self.casa = casa; self.caiu = caiu }

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        guard m.frameInfo.isMainFrame, m.frameInfo.securityOrigin.host == casa.host,
              let d = m.body as? [String: Any], let acao = d["acao"] as? String else { return replyHandler(nil, "recusado") }
        let numero = { (k: String) in (d[k] as? NSNumber).map(\.doubleValue).flatMap { $0.isFinite ? $0 : nil } }
        switch acao {
        case "ligar":
            Task {
                await som.liga()
                oculos.liga()
                replyHandler(true, nil)
            }
        case "desligar": oculos.desliga(); som.cala(); replyHandler(true, nil)
        case "som": replyHandler(["dado": som.pega(), "mic": som.microfone, "aviso": som.aviso], nil)
        case "tocar":
            guard let mp3 = Data(base64Encoded: d["dado"] as? String ?? "") else { return replyHandler(nil, "som ruim") }
            Task { await som.toca(mp3); replyHandler(true, nil) }
        case "calar": som.cala(); replyHandler(true, nil)
        case "falar": som.fala(String((d["texto"] as? String ?? "").prefix(300))); replyHandler(true, nil)
        case "compartilhar":
            guard let dado = Data(base64Encoded: d["dado"] as? String ?? "") else { return replyHandler(nil, "arquivo ruim") }
            replyHandler(envia(dado, String((d["nome"] as? String ?? "Relatorio.pdf").replacingOccurrences(of: "/", with: "-").prefix(80))), nil)
        case "lugar":
            let n = { (k: String) in CGFloat((d[k] as? NSNumber)?.doubleValue ?? 0) }
            video?.frame = CGRect(x: n("x"), y: n("y"), width: n("w"), height: n("h"))
            replyHandler(true, nil)
        case "quadro":
            Task {
                var r: [String: Any] = ["texto": oculos.texto, "calor": Calor.nome, "qps": oculos.qps]
                let lado = min(max(numero("lado") ?? 896, 64), 4096), q = min(max(numero("qualidade") ?? 0.7, 0.1), 1)
                if let f = await oculos.quadro(lado: lado, qualidade: q) {
                    r["jpeg"] = f.jpeg; r["w"] = f.tam.width; r["h"] = f.tam.height
                    r["real_w"] = f.q.im.width; r["real_h"] = f.q.im.height
                    r["idade_ms"] = Int(f.q.idade); r["app_ms"] = Int(f.q.app)
                }
                replyHandler(r, nil)
            }
        case "camera":
            let alta = d["alta"] as? Bool, qps = numero("qps").map { Int($0) }
            guard alta != nil || qps != nil else { return replyHandler(nil, "Diga alta: true ou false, ou qps") }
            if let q = qps, !Oculos.taxas.contains(q) { return replyHandler(nil, "qps pode ser 7, 15, 24 ou 30") }
            Task {
                let imagem = await oculos.camera(alta: alta, qps: qps)
                replyHandler(["alta": oculos.alta, "qps": oculos.qps, "video": imagem, "real_w": Int(oculos.real.width), "real_h": Int(oculos.real.height)], nil)
            }
        case "foto":
            Task {
                var r: [String: Any] = ["texto": oculos.texto]
                if let f = await oculos.tiraFoto() { r["jpeg"] = f.jpeg; r["w"] = f.tam.width; r["h"] = f.tam.height; r["reserva"] = f.reserva }
                replyHandler(r, nil)
            }
        case "ruido":
            Task {
                do { replyHandler(try await ruido(min(max(numero("segundos") ?? 10, 3), 60)), nil) } catch { replyHandler(nil, motivo(error)) }
            }
        case "calibraruido":
            if d["limpar"] as? Bool == true { Ajuste.db = nil; return replyHandler(["ajuste": 0, "calibrado": false], nil) }
            guard let db = numero("db"), (30...130).contains(db) else { return replyHandler(nil, "Diga o valor do decibelímetro, entre 30 e 130") }
            do {
                try som.compara(db)
                replyHandler(["ajuste": umaCasa(Ajuste.db ?? 0), "calibrado": true], nil)
            } catch { replyHandler(nil, motivo(error)) }
        case "ouvido":
            let (falas, parcial) = som.ouvido.tira(), ms = { (s: Double) in (s * 1000).rounded() }
            replyHandler([
                "falas": falas.map { ["id": $0.id, "texto": $0.texto, "confianca": $0.confianca.map { ($0 * 100).rounded() / 100 } ?? NSNull(), "inicio": ms($0.inicio), "fim": ms($0.fim)] as [String: Any] },
                "parcial": parcial.map { ["texto": $0.texto, "inicio": ms($0.inicio)] as [String: Any] } ?? NSNull(),
                "motor": som.ouvido.motor, "estado": som.ouvido.estado
            ] as [String: Any], nil)
        case "vocabulario":
            guard let p = d["palavras"] as? [String] else { return replyHandler(nil, "Diga palavras: uma lista de textos") }
            replyHandler(["total": som.ouvido.vocabulario(p)], nil)
        case "diario":
            let desde = Int(numero("desde") ?? 0)
            replyHandler(["linhas": oculos.diario.filter { $0.id > desde }.map { ["id": $0.id, "hora": ($0.hora.timeIntervalSince1970 * 1000).rounded(), "texto": $0.texto] as [String: Any] }], nil)
        case "versao":
            let i = { Bundle.main.object(forInfoDictionaryKey: $0) as? String ?? "" }
            replyHandler(["versao": i("CFBundleShortVersionString"), "build": i("CFBundleVersion"), "acoes": Self.acoes, "calor": Calor.nome, "qps": oculos.qps], nil)
        default: replyHandler(nil, "desconhecido")
        }
    }

    private func ruido(_ segundos: Double) async throws -> [String: Any] {
        guard !som.medindo else { throw Falha(texto: "medindo") }
        let tinha = oculos.temImagem
        oculos.somOcupado = true
        defer { oculos.somOcupado = false }
        let r: Result<(medida: Nivel.Medida, mic: String), Error>
        do { r = .success(try await som.mede(segundos)) } catch { r = .failure(error) }
        // Se a troca derrubou o vídeo, a Meta pede 2 s de som firme antes de abrir a câmera de novo
        if tinha, !oculos.temImagem { try? await Task.sleep(for: .seconds(2)) }
        let (m, mic) = try r.get(), a = Ajuste.db
        return ["leq": umaCasa(m.leq + (a ?? 0)), "max": umaCasa(m.max + (a ?? 0)), "min": umaCasa(m.min + (a ?? 0)),
                "segundos": umaCasa(m.segundos), "mic": mic, "modelo": Ajuste.modelo, "calibrado": a != nil, "ajuste": umaCasa(a ?? 0),
                "saturou": m.saturou, "video": oculos.temImagem]
    }

    private func umaCasa(_ x: Double) -> Double { (x * 10).rounded() / 10 }
    private func motivo(_ e: Error) -> String { (e as? Falha)?.texto ?? e.localizedDescription }

    private func envia(_ dado: Data, _ nome: String) -> Bool {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(nome)
        guard let v = video?.window?.rootViewController, (try? dado.write(to: u)) != nil else { return false }
        v.present(UIActivityViewController(activityItems: [u], applicationActivities: nil), animated: true)
        return true
    }

    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(a.request.url?.host == casa.host ? .allow : .cancel)
    }
    func webView(_ w: WKWebView, decidePolicyFor r: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let ok = (r.response as? HTTPURLResponse)?.statusCode == 200
        decisionHandler(ok ? .allow : .cancel)
        if !ok { caiu() }
    }
    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { caiu() }
    func webViewWebContentProcessDidTerminate(_ w: WKWebView) { w.reload() }
}
