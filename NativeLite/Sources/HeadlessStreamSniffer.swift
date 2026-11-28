import Foundation
import UIKit
import WebKit

/// Offscreen `WKWebView` JS-interceptor for embed players (such as VidSrc / VidLink / Vibix)
/// that dynamically assemble `.m3u8` / `.mp4` stream URLs in client-side JavaScript.
/// Hooks `fetch`, `XMLHttpRequest`, and `HTMLMediaElement.src` across all frames,
/// auto-clicks play buttons, and returns the first captured HLS stream URL.
@MainActor
final class HeadlessStreamSniffer: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    struct CapturedStream: Sendable {
        let url: String
        let referer: String
        let origin: String
    }

    private var webView: WKWebView?
    private var continuation: CheckedContinuation<CapturedStream?, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var targetReferer: String = ""
    private var targetOrigin: String = ""
    private var completed = false

    private static let handlerName = "streamSniffer"
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

    static func captureM3U8(from url: URL, timeoutSeconds: TimeInterval = 12) async -> CapturedStream? {
        let sniffer = HeadlessStreamSniffer()
        return await sniffer.run(url: url, html: nil, timeoutSeconds: timeoutSeconds)
    }

    static func captureM3U8(html: String, baseURL: URL, timeoutSeconds: TimeInterval = 12) async -> CapturedStream? {
        let sniffer = HeadlessStreamSniffer()
        return await sniffer.run(url: baseURL, html: html, timeoutSeconds: timeoutSeconds)
    }

    private func run(url: URL, html: String?, timeoutSeconds: TimeInterval) async -> CapturedStream? {
        let scheme = url.scheme ?? "https"
        let host = url.host ?? ""
        targetOrigin = "\(scheme)://\(host)"
        targetReferer = "\(targetOrigin)/"

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                self.startWebView(url: url, html: html, timeoutSeconds: timeoutSeconds)
            }
        } onCancel: {
            Task { @MainActor in
                self.finish(with: nil)
            }
        }
    }

    private func startWebView(url: URL, html: String?, timeoutSeconds: TimeInterval) {
        let contentController = WKUserContentController()
        contentController.add(self, name: Self.handlerName)
        contentController.addUserScript(WKUserScript(
            source: Self.hookScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))

        let config = WKWebViewConfiguration()
        config.userContentController = contentController
        config.websiteDataStore = .nonPersistent()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 180), configuration: config)
        wv.customUserAgent = Self.userAgent
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        wv.navigationDelegate = self
        if let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) ?? UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first {
            window.addSubview(wv)
        }
        self.webView = wv

        if let html {
            wv.loadHTMLString(html, baseURL: url)
        } else {
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeoutSeconds)
            req.setValue(targetReferer, forHTTPHeaderField: "Referer")
            wv.load(req)
        }

        timeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
            await MainActor.run {
                self?.finish(with: nil)
            }
        }
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !completed,
              message.name == Self.handlerName,
              let raw = message.body as? String,
              let streamURL = Self.normalizedStreamURL(raw) else { return }
        finish(with: CapturedStream(url: streamURL, referer: targetReferer, origin: targetOrigin))
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        if let urlString = navigationAction.request.url?.absoluteString,
           let streamURL = Self.normalizedStreamURL(urlString) {
            finish(with: CapturedStream(url: streamURL, referer: targetReferer, origin: targetOrigin))
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        // Ignore transient sub-frame cancellations; timeout handles total failure.
    }

    private func finish(with result: CapturedStream?) {
        guard !completed else { return }
        completed = true
        timeoutTask?.cancel()
        timeoutTask = nil
        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: Self.handlerName)
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
        continuation?.resume(returning: result)
        continuation = nil
    }

    private static func normalizedStreamURL(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("//") { text = "https:" + text }
        guard text.lowercased().contains(".m3u8"),
              let url = httpsURL(text) else { return nil }
        return url.absoluteString
    }

    private static let hookScript = """
    (function() {
      if (window.__ilampaSnifferInstalled) return;
      window.__ilampaSnifferInstalled = true;

      function report(u) {
        try {
          if (typeof u === 'string' && u.toLowerCase().indexOf('.m3u8') !== -1) {
            window.webkit.messageHandlers.streamSniffer.postMessage(u);
          }
        } catch (e) {}
      }

      if (window.fetch) {
        const origFetch = window.fetch;
        window.fetch = function(input, init) {
          try {
            const url = (typeof input === 'string') ? input : (input && input.url);
            report(url);
          } catch (e) {}
          return origFetch.apply(this, arguments).then(function(resp) {
            try { if (resp && resp.url) report(resp.url); } catch (e) {}
            return resp;
          });
        };
      }

      if (window.XMLHttpRequest) {
        const origOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function(method, url) {
          try { report(url); } catch (e) {}
          return origOpen.apply(this, arguments);
        };
      }

      try {
        const desc = Object.getOwnPropertyDescriptor(HTMLMediaElement.prototype, 'src');
        if (desc && desc.set) {
          Object.defineProperty(HTMLMediaElement.prototype, 'src', {
            configurable: true,
            get: desc.get,
            set: function(val) {
              report(val);
              return desc.set.call(this, val);
            }
          });
        }
      } catch (e) {}

      let clicks = 0;
      const timer = setInterval(function() {
        clicks++;
        try {
          const btn = document.querySelector('button svg') ? document.querySelector('button svg').closest('button') : null;
          const fallback = document.querySelector('.play, [aria-label*="Play" i], button');
          const target = btn || fallback;
          if (target) target.click();
        } catch (e) {}
        if (clicks >= 6) clearInterval(timer);
      }, 1200);
    })();
    """
}
