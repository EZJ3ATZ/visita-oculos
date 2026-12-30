import SwiftUI
import WebKit

struct Pagina: UIViewRepresentable {
    let url: URL
    let oculos: Oculos
    @Binding var falhou: Bool

    func makeCoordinator() -> Ponte { Ponte(oculos: oculos, casa: url) { falhou = true } }

    func makeUIView(context: Context) -> UIView {
        let fundo = UIView()
        let video = UIImageView()
        video.contentMode = .scaleAspectFill
        video.clipsToBounds = true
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
        oculos.mostra = { [weak video] in video?.image = $0 }
        w.load(URLRequest(url: url, timeoutInterval: 20))
        return fundo
    }

    func updateUIView(_ v: UIView, context: Context) {}

    static func dismantleUIView(_ v: UIView, coordinator: Ponte) {
        for case let w as WKWebView in v.subviews { w.configuration.userContentController.removeAllScriptMessageHandlers() }
    }
}

/// Os pedidos da página: ligar, desligar, me dá a imagem de agora, fala isto no óculos.
@MainActor
final class Ponte: NSObject, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    private let oculos: Oculos
    private let som = Som()
    private let casa: URL
    private let caiu: () -> Void
    weak var video: UIImageView?

    init(oculos: Oculos, casa: URL, caiu: @escaping () -> Void) { self.oculos = oculos; self.casa = casa; self.caiu = caiu }

    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
        guard m.frameInfo.isMainFrame, m.frameInfo.securityOrigin.host == casa.host,
              let d = m.body as? [String: Any], let acao = d["acao"] as? String else { return replyHandler(nil, "recusado") }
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
                var r: [String: Any] = ["texto": oculos.texto]
                if let (jpeg, tam) = await oculos.quadro() { r["jpeg"] = jpeg; r["w"] = tam.width; r["h"] = tam.height }
                replyHandler(r, nil)
            }
        default: replyHandler(nil, "desconhecido")
        }
    }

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
