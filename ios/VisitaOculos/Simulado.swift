#if DEBUG
import Foundation
import MWDATMockDevice

/// Óculos de mentira, só na versão de teste: abre com -simulado /caminho/video.mov -foto /caminho/foto.jpg
@MainActor
enum Simulado {
    static func ligaSePedido() {
        guard let v = UserDefaults.standard.string(forKey: "simulado") else { return }
        MockDeviceKit.shared.enable()
        do {
            let o = try MockDeviceKit.shared.pairGlasses(model: .metaGlasses)
            o.powerOn(); o.unfold(); o.don()
            o.services.camera.setCameraFeed(fileURL: URL(fileURLWithPath: v))
            if let f = UserDefaults.standard.string(forKey: "foto") { o.services.camera.setCapturedImage(fileURL: URL(fileURLWithPath: f)) }
        } catch { print("[Simulado] \(error)") }
    }
}
#endif
