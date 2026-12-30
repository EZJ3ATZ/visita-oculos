import MWDATCore
import SwiftUI

@main
struct VisitaOculosApp: App {
    @StateObject private var oculos: Oculos

    init() {
        do { try Wearables.configure(); Oculos.pronto = true } catch { print("[Oculos] SDK da Meta: \(error)") }
        #if DEBUG
        Simulado.ligaSePedido()
        #endif
        _oculos = StateObject(wrappedValue: Oculos())
    }

    var body: some Scene { WindowGroup { Tela(oculos: oculos).preferredColorScheme(.dark) } }
}

/// O vídeo do óculos fica embaixo; por cima, a página da visita, transparente, que vem do nosso servidor.
/// Assim a tela muda sem instalar o app de novo.
struct Tela: View {
    @ObservedObject var oculos: Oculos
    @AppStorage("endereco") private var endereco = ""
    @State private var proposto: URL?
    @State private var falhou = false
    @State private var vez = 0

    private var url: URL? {
        #if DEBUG
        if let u = UserDefaults.standard.string(forKey: "teste") { return URL(string: u) }
        #endif
        return URL(string: endereco).flatMap { $0.scheme == "https" ? $0 : nil }
    }

    var body: some View {
        ZStack {
            Color(red: 0, green: 0.137, blue: 0.118)
            if let url, !falhou {
                Pagina(url: url, oculos: oculos, falhou: $falhou).id("\(url.absoluteString)#\(vez)")
            } else {
                VStack(spacing: 16) {
                    Text("Visita pelo óculos").font(.largeTitle.bold())
                    Text(falhou ? "O computador não respondeu. Abra o programa da visita nele e aponte a câmera do iPhone para o QR." : "Abra o programa da visita no computador e aponte a câmera do iPhone para o QR.")
                        .multilineTextAlignment(.center)
                    if falhou {
                        Button("Tentar de novo") { falhou = false; vez += 1 }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    }
                }.padding(28)
            }
        }
        .ignoresSafeArea()
        .onOpenURL { recebe($0) }
        .alert("Ligar neste computador?", isPresented: Binding(get: { proposto != nil }, set: { if !$0 { proposto = nil } })) {
            Button("Ligar") { if let p = proposto { endereco = p.absoluteString; falhou = false; vez += 1 } }
            Button("Cancelar", role: .cancel) {}
        } message: { Text("A imagem do óculos vai para \(proposto?.host ?? "").") }
    }

    private func recebe(_ u: URL) {
        let c = URLComponents(url: u, resolvingAgainstBaseURL: false)
        if u.host == "abrir", let t = c?.queryItems?.first(where: { $0.name == "u" })?.value, let novo = URL(string: t), novo.scheme == "https" {
            proposto = novo
        } else if c?.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true {
            Task { await oculos.voltouDoMetaAI(u) }
        }
    }
}
