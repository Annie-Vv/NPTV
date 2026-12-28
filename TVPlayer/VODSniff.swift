import Foundation
import WebKit

/// 网页嗅探解析（TVBox type 0）：隐藏 WKWebView 打开「解析页 + 剧集地址」，
/// 轮询页面资源与 video 元素，抓第一个 m3u8 / mp4 地址。iOS 有 WKWebView，可用。
@MainActor
enum VODSniff {
    static func sniff(page: String, headers: [String: String], click: String = "",
                      timeout: TimeInterval = 15) async -> String? {
        guard let url = URL(string: page) else { return nil }
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
        web.customUserAgent = headers["User-Agent"] ?? headers["user-agent"] ?? VODService.userAgent
        var req = URLRequest(url: url, timeoutInterval: timeout)
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        web.load(req)
        let deadline = Date().addingTimeInterval(timeout)
        var clicked = false
        while Date() < deadline {
            if Task.isCancelled { web.stopLoading(); return nil }
            try? await Task.sleep(nanoseconds: 500_000_000)
            let js = """
            (function(){
              var out=[];
              try{performance.getEntriesByType('resource').forEach(function(e){out.push(e.name)})}catch(e){}
              document.querySelectorAll('video,source').forEach(function(v){if(v.src)out.push(v.src);if(v.currentSrc)out.push(v.currentSrc)});
              return out.join('\\n');
            })()
            """
            if let text = try? await web.evaluateJavaScript(js) as? String {
                for line in text.split(separator: "\n") {
                    let s = String(line)
                    let low = s.lowercased()
                    if low.hasPrefix("http"), low.contains(".m3u8") || low.contains(".mp4") {
                        web.stopLoading()
                        return s
                    }
                }
            }
            if !clicked {
                clicked = true
                let clickJS = click.isEmpty
                    ? "document.querySelectorAll('video').forEach(function(v){try{v.muted=true;v.play()}catch(e){}});"
                    : click
                _ = try? await web.evaluateJavaScript(clickJS)
            }
        }
        web.stopLoading()
        return nil
    }
}
