import SwiftUI
import UniformTypeIdentifiers
import WebKit
#if os(macOS)
import AppKit
typealias PlatformViewRepresentable = NSViewRepresentable
#else
import UIKit
typealias PlatformViewRepresentable = UIViewRepresentable
#endif

/// The app window shows the same HTML interface as the Python version,
/// served by the local AppServer.
struct WebView: PlatformViewRepresentable {
    let url: URL
    /// Changing it reloads the page (e.g. after the server was restarted).
    let reloadToken: Int

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { makeWebView(context) }
    func updateNSView(_ web: WKWebView, context: Context) { update(web, context) }
    #else
    func makeUIView(context: Context) -> WKWebView { makeWebView(context) }
    func updateUIView(_ web: WKWebView, context: Context) { update(web, context) }
    #endif

    private func makeWebView(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()  // keeps the UI settings (localStorage)
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif
        config.mediaTypesRequiringUserActionForPlayback = []
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.uiDelegate = context.coordinator
        #if DEBUG
        web.isInspectable = true  // Safari › Entwickler
        #endif
        #if os(iOS)
        web.isOpaque = false
        web.backgroundColor = .systemBackground
        web.scrollView.contentInsetAdjustmentBehavior = .never
        #endif
        context.coordinator.token = reloadToken
        web.load(URLRequest(url: url))
        return web
    }

    private func update(_ web: WKWebView, _ context: Context) {
        let c = context.coordinator
        if c.token != reloadToken || c.url != url {
            c.token = reloadToken
            c.url = url
            web.load(URLRequest(url: url))
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var url: URL
        var token = 0

        init(url: URL) { self.url = url }

        /// Links to other sites open in the browser, not in the app window.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let target = action.request.url else { return decisionHandler(.allow) }
            let local = target.host == url.host && target.port == url.port
            if local || target.scheme == "about" || target.scheme == "blob" || target.scheme == "data" {
                return decisionHandler(.allow)
            }
            decisionHandler(.cancel)
            #if os(macOS)
            NSWorkspace.shared.open(target)
            #else
            UIApplication.shared.open(target)
            #endif
        }

        /// Server not ready yet (or restarting): try again shortly.
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            let e = error as NSError
            let retry: Set<Int> = [NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
                                   NSURLErrorTimedOut, NSURLErrorNotConnectedToInternet]
            guard e.domain == NSURLErrorDomain, retry.contains(e.code) else { return }
            let url = self.url
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { webView.load(URLRequest(url: url)) }
        }

        /// The web content process can be terminated by the system (memory, background).
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            webView.load(URLRequest(url: url))
        }

        /// target="_blank" links.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let target = action.request.url {
                #if os(macOS)
                NSWorkspace.shared.open(target)
                #else
                UIApplication.shared.open(target)
                #endif
            }
            return nil
        }

        #if os(macOS)
        /// <input type="file"> ("Datei transkribieren") needs a native open panel on the Mac.
        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
            let panel = NSOpenPanel()
            panel.allowsMultipleSelection = parameters.allowsMultipleSelection
            panel.canChooseDirectories = false
            panel.canChooseFiles = true
            panel.allowedContentTypes = [.audio, .movie, .audiovisualContent]
            if let window = webView.window {
                panel.beginSheetModal(for: window) { completionHandler($0 == .OK ? panel.urls : nil) }
            } else {
                completionHandler(panel.runModal() == .OK ? panel.urls : nil)
            }
        }
        #endif
    }
}
