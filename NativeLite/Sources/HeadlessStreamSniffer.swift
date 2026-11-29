import Foundation
import Network
import UIKit
import WebKit

/// Offscreen `WKWebView` JS-interceptor for embed players (HDVB, Vibix, ZetflixDB, VidSrc, VidLink, Videasy)
/// that dynamically assemble `.m3u8` / `.mp4` stream URLs in client-side JavaScript.
/// Hooks `fetch` (URL + response text), `XMLHttpRequest` (URL + `responseText`), and `HTMLMediaElement.src`
/// across all frames, routes through local Xray HTTP proxy when active, auto-clicks play controls,
/// and returns the first captured stream URL.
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

    private static let maxConcurrentSniffers = 2
    private static var activeSniffers = 0
    private static var waiters: [CheckedContinuation<Void, Never>] = []

    static func captureM3U8(from url: URL, referer: String? = nil, timeoutSeconds: TimeInterval = 18) async -> CapturedStream? {
        await acquireSlot()
        defer { releaseSlot() }
        if Task.isCancelled { return nil }
        let sniffer = HeadlessStreamSniffer()
        return await sniffer.run(url: url, html: nil, referer: referer, timeoutSeconds: timeoutSeconds)
    }

    static func captureM3U8(html: String, baseURL: URL, referer: String? = nil, timeoutSeconds: TimeInterval = 18) async -> CapturedStream? {
        await acquireSlot()
        defer { releaseSlot() }
        if Task.isCancelled { return nil }
        let sniffer = HeadlessStreamSniffer()
        return await sniffer.run(url: baseURL, html: html, referer: referer, timeoutSeconds: timeoutSeconds)
    }

    private static func acquireSlot() async {
        if activeSniffers < maxConcurrentSniffers {
            activeSniffers += 1
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    private static func releaseSlot() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            activeSniffers = max(0, activeSniffers - 1)
        }
    }

    private func run(url: URL, html: String?, referer: String?, timeoutSeconds: TimeInterval) async -> CapturedStream? {
        let scheme = url.scheme ?? "https"
        let host = url.host ?? ""
        targetOrigin = "\(scheme)://\(host)"
        targetReferer = referer ?? "\(targetOrigin)/"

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
        let store = WKWebsiteDataStore.nonPersistent()
        if XrayCoreService.shared.isRunning,
           let port = XrayCoreService.shared.activeSOCKSPort,
           let nwPort = NWEndpoint.Port(rawValue: port) {
            store.proxyConfigurations = [
                ProxyConfiguration(socksv5Proxy: .hostPort(host: .ipv4(.loopback), port: nwPort))
            ]
        }
        config.websiteDataStore = store
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []

        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 180), configuration: config)
        wv.customUserAgent = Self.userAgent
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        wv.navigationDelegate = self
        let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) ?? UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows)
            .first
        if let window {
            window.addSubview(wv)
        }
        print("[Sniffer] start url=\(url.absoluteString) hasHTML=\(html != nil) hasWindow=\(window != nil)")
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
              let raw = message.body as? String else { return }
        if raw.hasPrefix("DBG:") {
            print("[Sniffer] \(raw)")
            return
        }
        guard let streamURL = Self.normalizedStreamURL(raw) else { return }
        print("[Sniffer] CAPTURED url=\(streamURL)")
        finish(with: CapturedStream(url: streamURL, referer: targetReferer, origin: targetOrigin))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        print("[Sniffer] didFinish url=\(webView.url?.absoluteString ?? "-")")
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

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame,
           let http = navigationResponse.response as? HTTPURLResponse,
           http.statusCode >= 400 {
            print("[Sniffer] HTTP \(http.statusCode) on main frame, aborting early")
            decisionHandler(.cancel)
            finish(with: nil)
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        print("[Sniffer] didFail: \(error.localizedDescription)")
        finish(with: nil)
    }

    func webView(_ webView: WKWebView, didFailProvisionalLoadWithError error: Error) {
        print("[Sniffer] didFailProvisional: \(error.localizedDescription)")
        finish(with: nil)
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
            .replacingOccurrences(of: "\\/", with: "/")
        if text.hasPrefix("//") { text = "https:" + text }
        let lower = text.lowercased()
        guard (lower.contains(".m3u8") || lower.contains(".mp4")),
              !lower.contains("pixel.png"),
              !lower.contains("adfox"),
              !lower.contains("/v/") ,
              let url = httpsURL(text) else { return nil }
        return url.absoluteString
    }

    private static let hookScript = """
    (function() {
      if (window.__ilampaSnifferInstalled) return;
      window.__ilampaSnifferInstalled = true;

      function report(val) {
        if (!val || typeof val !== 'string') return;
        const lower = val.toLowerCase();
        if (lower.includes('.m3u8') || lower.includes('.mp4') || val.startsWith('DBG:')) {
          try {
            window.webkit.messageHandlers.streamSniffer.postMessage(val);
          } catch (e) {}
        }
      }

      function scanText(text, url) {
        try {
          if (typeof text !== 'string' || text.length < 10 || text.length > 2000000) return;
          const normalized = text.replace(/\\\\\\//g, '/');
          const m3u8 = normalized.match(/https?:\\/\\/[^\\s"'<>]+\\.m3u8[^\\s"'<>]*/i);
          if (m3u8 && m3u8[0]) { report(m3u8[0]); return; }
          const mp4 = normalized.match(/https?:\\/\\/[^\\s"'<>]+\\.mp4[^\\s"'<>]*/i);
          if (mp4 && mp4[0]) { report(mp4[0]); }
        } catch (e) {}
      }

      if (window.fetch) {
        const origFetch = window.fetch;
        window.fetch = function(input, init) {
          let reqUrl = '';
          try {
            reqUrl = (typeof input === 'string') ? input : (input && input.url) || '';
            report(reqUrl);
          } catch (e) {}
          return origFetch.apply(this, arguments).then(function(resp) {
            try {
              if (resp && resp.url) report(resp.url);
              if (resp && resp.clone) {
                resp.clone().text().then(function(t) { scanText(t, resp.url || reqUrl); }).catch(function() {});
              }
            } catch (e) {}
            return resp;
          });
        };
      }

      if (window.XMLHttpRequest) {
        const origOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function(method, url) {
          try {
            report(url);
            this.addEventListener('load', function() {
              try {
                if (this.responseURL) report(this.responseURL);
                if (typeof this.responseText === 'string') scanText(this.responseText, this.responseURL || url);
              } catch (e) {}
            });
          } catch (e) {}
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

      let clicked = new WeakSet();
      let clicks = 0;
      const timer = setInterval(function() {
        clicks++;
        try {
          document.querySelectorAll('video, source').forEach(function(el) {
            if (el.src) report(el.src);
            if (el.currentSrc) report(el.currentSrc);
            if (el.tagName === 'VIDEO' && el.paused && el.play) {
              try { el.muted = true; el.play().catch(function(){}); } catch(e) {}
            }
          });
          const selectors = [
            '.play, [class*="play" i], [aria-label*="play" i]',
            'pjsdiv',
            '[id^="player"]',
            'button svg',
            'button'
          ];
          let didClick = 0;
          for (const sel of selectors) {
            const list = document.querySelectorAll(sel);
            for (const el of list) {
              const target = el.closest ? (el.closest('button') || el) : el;
              if (!clicked.has(target)) {
                clicked.add(target);
                target.click();
                didClick++;
                if (didClick >= 2) break;
              }
            }
            if (didClick >= 2) break;
          }
        } catch (e) {}
        if (clicks >= 32) clearInterval(timer);
      }, 900);
    })();
    """
}
