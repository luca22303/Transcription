import Foundation
import VorlesungKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Platform services: staying awake, trash, "Save as", "Show in Finder/Files",
// and where data lives.

enum Storage {
    /// Recordings and transcripts. On the iPad this folder is visible in the
    /// Files app ("Auf meinem iPad › Vorlesung"); on the Mac it is the app's
    /// Documents folder in its sandbox container.
    static var dataDir: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        #if os(macOS)
        return docs.appendingPathComponent("Vorlesungen", isDirectory: true)
        #else
        return docs
        #endif
    }

    /// Downloaded speech models (not backed up, can be downloaded again).
    static var modelsDir: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = support.appendingPathComponent("Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        excludeFromBackup(dir)
        return dir
    }
}

final class AppleSystemServices: SystemServices {
    private let lock = NSLock()
    private var active = 0

    func beginActivity(_ reason: String) -> AnyObject? {
        #if os(macOS)
        // No App Nap, no idle sleep while recording/transcribing.
        return ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: reason)
        #else
        lock.lock(); active += 1; lock.unlock()
        DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = true }
        return NSNumber(value: 1)
        #endif
    }

    func endActivity(_ token: AnyObject?) {
        guard let token else { return }
        #if os(macOS)
        if let activity = token as? NSObjectProtocol { ProcessInfo.processInfo.endActivity(activity) }
        #else
        _ = token
        lock.lock(); active = max(0, active - 1); let idle = active == 0; lock.unlock()
        if idle { DispatchQueue.main.async { UIApplication.shared.isIdleTimerDisabled = false } }
        #endif
    }

    func moveToTrash(_ url: URL) -> Bool {
        #if os(macOS)
        return (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil
        #else
        return false  // the engine then uses a hidden ".Papierkorb" folder
        #endif
    }
}

/// A value delivered once from another thread (dialog results).
final class Answer<T>: @unchecked Sendable {
    private var value: T?
    private let done = DispatchSemaphore(value: 0)

    func set(_ v: T) {
        value = v
        done.signal()
    }

    func wait() -> T {
        done.wait()
        return value!
    }
}

/// Runs `body` on the main thread and waits for it (the server runs on background threads).
func onMain<T>(_ body: () -> T) -> T {
    Thread.isMainThread ? body() : DispatchQueue.main.sync(execute: body)
}

#if os(macOS)

final class MacSaveDialog: SaveDialog {
    func save(suggestedName: String, write: @escaping (URL) throws -> URL) throws -> String? {
        // Called on a server thread: show the panel as a sheet on the main
        // thread and wait for the answer.
        let answer = Answer<URL?>()
        DispatchQueue.main.async {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedName
            panel.canCreateDirectories = true
            panel.isExtensionHidden = false
            NSApp.activate()
            let finish: (NSApplication.ModalResponse) -> Void = { answer.set($0 == .OK ? panel.url : nil) }
            if let window = NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible) {
                panel.beginSheetModal(for: window, completionHandler: finish)
            } else {
                panel.begin(completionHandler: finish)
            }
        }
        guard let chosen = answer.wait() else { return nil }
        let written = try write(chosen)
        return written.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }
}

func reveal(_ url: URL) {
    DispatchQueue.main.async { NSWorkspace.shared.activateFileViewerSelecting([url]) }
}

#else

/// iPad: the file is written to a temporary folder and handed to the share
/// sheet ("In Dateien sichern", AirDrop, Mail, GoodNotes, …).
final class SharePanelSaveDialog: SaveDialog {
    func save(suggestedName: String, write: @escaping (URL) throws -> URL) throws -> String? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Export-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = try write(dir.appendingPathComponent(suggestedName))
        let answer = Answer<Bool>()
        let shown: Bool = onMain {
            guard let presenter = topViewController() else { return false }
            let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
            sheet.completionWithItemsHandler = { _, ok, _, _ in answer.set(ok) }
            if let popover = sheet.popoverPresentationController {
                popover.sourceView = presenter.view
                let b = presenter.view.bounds
                popover.sourceRect = CGRect(x: b.maxX - 80, y: b.minY + 60, width: 1, height: 1)
                popover.permittedArrowDirections = [.up]
            }
            presenter.present(sheet, animated: true)
            return true
        }
        if !shown { throw VorlesungError.conflict("Teilen ist gerade nicht möglich.") }
        let completed = answer.wait()
        try? FileManager.default.removeItem(at: dir)
        return completed ? file.lastPathComponent : nil
    }
}

func topViewController() -> UIViewController? {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? scenes.first?.windows.first
    var top = window?.rootViewController
    while let next = top?.presentedViewController { top = next }
    return top
}

/// Opens the Files app at the session folder.
func reveal(_ url: URL) {
    var components = URLComponents()
    components.scheme = "shareddocuments"
    components.path = url.path
    guard let link = components.url else { return }
    DispatchQueue.main.async { UIApplication.shared.open(link) }
}

#endif
