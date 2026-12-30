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
        // 2.5.0（Bug 14）：只认真正的媒体地址（path 后缀；?url= 内嵌的取出来；广告主机去掉），
        // 有 m3u8 优先 m3u8；先只看到 mp4 时再等最多 2 秒看有没有 m3u8（片头广告多是短 mp4）
        let ads = VODConfigExtras.adHosts()
        var seen: [String] = []
        var mp4Since: Date?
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
                    if !seen.contains(s) { seen.append(s) }
                }
                if let best = MediaURL.pickSniffed(seen, adHosts: ads) {
                    if best.lowercased().contains(".m3u8") {
                        web.stopLoading()
                        return best
                    }
                    if mp4Since == nil { mp4Since = Date() }
                    if let t = mp4Since, Date().timeIntervalSince(t) >= 2 {
                        web.stopLoading()
                        return best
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
        return MediaURL.pickSniffed(seen, adHosts: ads)
    }
}

/// 网页通道（第三通道）：隐藏 WKWebView 直接加载接口 URL，等 JS 挑战 / 跳转跑完后取正文解析。
/// URLSession 双超时（DNS/路由被拦）和 HTML 挑战页（WAF JS 挑战）时，
/// WebKit 的网络栈 + 真浏览器环境可能过得去。只 GET，主线程，超时清理。
@MainActor
enum VODWebFetch {
    static func fetch(_ url: URL, timeout: TimeInterval = 10) async -> Data? {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
        web.customUserAgent = VODService.userAgent
        web.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout))
        let deadline = Date().addingTimeInterval(timeout)
        var last = ""
        // XML 接口 innerText 会丢标签，用 XMLSerializer；JSON/HTML 用 innerText
        let js = """
        (function(){
          try{
            if(document.contentType && document.contentType.indexOf('xml')>=0){
              return new XMLSerializer().serializeToString(document);
            }
          }catch(e){}
          return document.body ? document.body.innerText : '';
        })()
        """
        while Date() < deadline {
            if Task.isCancelled { web.stopLoading(); return nil }
            try? await Task.sleep(nanoseconds: 700_000_000)
            if let text = try? await web.evaluateJavaScript(js) as? String, !text.isEmpty {
                last = text
                let low = text.lowercased()
                // 拿到像接口数据的正文就提前返回，不等满超时
                if low.contains("vod_id") || low.contains("\"list\"") || low.contains("<rss")
                    || low.contains("videolist") || low.contains("\"class\"") {
                    web.stopLoading()
                    return Data(text.utf8)
                }
            }
        }
        web.stopLoading()
        return last.isEmpty ? nil : Data(last.utf8)
    }
}
