import SwiftUI
import VorlesungKit
#if os(macOS)
import AppKit
#endif

/// Starts the engine (recording, transcription, archive) and the local server
/// the interface talks to. One instance for the whole app.
final class AppModel: ObservableObject {
    static let shared = AppModel()

    /// Fixed port, so the interface settings (stored per address) are kept.
    /// If it is taken, the server picks a free one.
    static let preferredPort: UInt16 = 47_652

    let server: AppServer?
    let startupError: String?
    @Published var url: URL?
    @Published var reloadToken = 0

    private init() {
        #if os(macOS)
        let platform = "mac"
        Engine.noSoundWarning = "Kein Ton vom Mikrofon. Mikrofon-Zugriff erlauben: "
            + "Systemeinstellungen › Datenschutz & Sicherheit › Mikrofon › Vorlesung."
        #else
        let platform = "ipad"
        Engine.noSoundWarning = "Kein Ton vom Mikrofon. Mikrofon-Zugriff erlauben: "
            + "Einstellungen › Apps › Vorlesung › Mikrofon."
        #endif
        do {
            let engine = try Engine(outputDir: Storage.dataDir, audio: AppleAudioBackend(),
                                    system: AppleSystemServices())
            let html = Bundle.main.url(forResource: "ui", withExtension: "html")
            let server = try AppServer(engine: engine, port: Self.preferredPort, platform: platform,
                                       uiHTML: { html.flatMap { try? Data(contentsOf: $0) } ?? Data("ui.html fehlt".utf8) })
            #if os(macOS)
            server.saveDialog = MacSaveDialog()
            #else
            server.saveDialog = SharePanelSaveDialog()
            #endif
            server.reveal = { reveal($0) }
            server.start()
            self.server = server
            self.startupError = nil
            self.url = server.url
            loadModel()
            engine.enableCompression()
        } catch {
            self.server = nil
            self.startupError = error.localizedDescription
        }
    }

    /// Back in the foreground: iOS may have closed the server socket while the
    /// app was suspended. A failed model download is retried.
    func becameActive() {
        guard let server else { return }
        if server.engine.modelFailed { loadModel() }
        DispatchQueue.global().async {
            if server.http.restartIfNeeded() {
                DispatchQueue.main.async {
                    self.url = server.url
                    self.reloadToken += 1
                }
            }
        }
    }

    var engine: Engine? { server?.engine }

    private func loadModel() {
        server?.engine.loadModelAsync { status in
            try WhisperRecognizer.load(modelsDir: Storage.modelsDir, status: status)
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Group {
            if let url = model.url {
                WebView(url: url, reloadToken: model.reloadToken)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                    Text("Vorlesung konnte nicht starten").font(.headline)
                    Text(model.startupError ?? "").foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(40)
            }
        }
        #if os(macOS)
        .frame(minWidth: 760, minHeight: 520)
        #endif
    }
}

@main
struct VorlesungApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    #endif
    @StateObject private var model = AppModel.shared
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        #if os(macOS)
        Window("Vorlesung", id: "main") {
            ContentView(model: model)
                .onChange(of: phase) { _, newPhase in
                    if newPhase == .active { model.becameActive() }
                }
        }
        .defaultSize(width: 1180, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
        #else
        WindowGroup {
            ContentView(model: model)
                .ignoresSafeArea(.container, edges: .bottom)
                .onChange(of: phase) { _, newPhase in
                    if newPhase == .active { model.becameActive() }
                }
        }
        #endif
    }
}

#if os(macOS)
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Quitting during a recording: ask, then finish it properly (the rest is
    /// transcribed and saved) before the app quits.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let engine = AppModel.shared.engine, engine.busy else {
            return .terminateNow
        }
        let alert = NSAlert()
        alert.messageText = "Aufnahme läuft noch"
        alert.informativeText = "Beim Beenden wird die Aufnahme gespeichert und der Rest noch transkribiert. "
            + "Das kann einen Moment dauern."
        alert.addButton(withTitle: "Speichern und beenden")
        alert.addButton(withTitle: "Abbrechen")
        guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        DispatchQueue.global().async {
            engine.stop()
            engine.wait(600)
            DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }
}
#endif
