// 影视（点播）功能的界面翻译：键是简体中文原文，值依次为繁体中文、英文（其他语言缺省时用英文）。

enum L10nVOD {
    static func add(_ t: inout [String: [String]]) {
        if t["影视运行日志"] == nil { t["影视运行日志"] = ["影視運行日誌", "VOD Log"] }
        if t["警告和错误"] == nil { t["警告和错误"] = ["警告和錯誤", "Warnings & Errors"] }
        if t["暂无日志"] == nil { t["暂无日志"] = ["暫無日誌", "No log yet"] }
        if t["清空日志？"] == nil { t["清空日志？"] = ["清空日誌？", "Clear the log?"] }
        if t["查看日志"] == nil { t["查看日志"] = ["查看日誌", "View Log"] }
        if t["错误"] == nil { t["错误"] = ["錯誤", "Error"] }
        if t["警告"] == nil { t["警告"] = ["警告", "Warning"] }
        if t["关闭"] == nil { t["关闭"] = ["關閉", "Close"] }
        if t["%@ 个可用影视源，已跳过 %@ 个安卓插件源"] == nil { t["%@ 个可用影视源，已跳过 %@ 个安卓插件源"] = ["%@ 個可用影視源，已略過 %@ 個安卓外掛源", "%@ usable VOD sources, skipped %@ Android plugin sources"] }
        if t["%@ 个已存在，未重复添加"] == nil { t["%@ 个已存在，未重复添加"] = ["%@ 個已存在，未重複新增", "%@ already exist, not added again"] }
        if t["%@ 个结果"] == nil { t["%@ 个结果"] = ["%@ 個結果", "%@ results"] }
        if t["%@ 部"] == nil { t["%@ 部"] = ["%@ 部", "%@ titles"] }
        if t["下一集"] == nil { t["下一集"] = ["下一集", "Next Episode"] }
        if t["不搜索"] == nil { t["不搜索"] = ["不搜尋", "No search"] }
        if t["主演"] == nil { t["主演"] = ["主演", "Cast"] }
        if t["保存"] == nil { t["保存"] = ["儲存", "Save"] }
        if t["倍速"] == nil { t["倍速"] = ["倍速", "Speed"] }
        if t["倒序"] == nil { t["倒序"] = ["倒序", "Descending"] }
        if t["全部测速"] == nil { t["全部测速"] = ["全部測速", "Test All"] }
        if t["剧集地址不是直接的视频地址（网页播放页）时，按顺序把“解析接口 + 剧集地址”请求一遍，取返回里的视频地址。直链总是优先直接播放。"] == nil { t["剧集地址不是直接的视频地址（网页播放页）时，按顺序把“解析接口 + 剧集地址”请求一遍，取返回里的视频地址。直链总是优先直接播放。"] = ["劇集網址不是直接的影片網址（網頁播放頁）時，依序請求「解析介面 + 劇集網址」，取回傳中的影片網址。直連網址一律優先直接播放。", "When an episode URL is a web page rather than a video, each parser is tried in order as “parser URL + episode URL” and the video URL is taken from the response. Direct links are always played directly first."] }
        if t["历史与收藏"] == nil { t["历史与收藏"] = ["歷史與收藏", "History & Favorites"] }
        if t["参与全局搜索"] == nil { t["参与全局搜索"] = ["參與全域搜尋", "Include in Search"] }
        if t["只导入 type 0 / 1 的苹果CMS站点和解析接口；依赖安卓插件（jar / js）的站点 iOS 无法运行，会被跳过。"] == nil { t["只导入 type 0 / 1 的苹果CMS站点和解析接口；依赖安卓插件（jar / js）的站点 iOS 无法运行，会被跳过。"] = ["只匯入 type 0 / 1 的蘋果CMS站點和解析介面；依賴安卓外掛（jar / js）的站點 iOS 無法執行，會被略過。", "Only type 0 / 1 MacCMS sites and parsers are imported; sites that depend on Android plugins (jar / js) cannot run on iOS and are skipped."] }
        if t["可用 · %@ · %@ 部"] == nil { t["可用 · %@ · %@ 部"] = ["可用 · %@ · %@ 部", "OK · %@ · %@ titles"] }
        if t["名称（可留空）"] == nil { t["名称（可留空）"] = ["名稱（可留空）", "Name (optional)"] }
        if t["失败"] == nil { t["失败"] = ["失敗", "Failed"] }
        if t["完成"] == nil { t["完成"] = ["完成", "Done"] }
        if t["导入"] == nil { t["导入"] = ["匯入", "Import"] }
        if t["导入 %@ 个解析接口"] == nil { t["导入 %@ 个解析接口"] = ["匯入 %@ 個解析介面", "Import %@ parsers"] }
        if t["导入 TVBox 配置"] == nil { t["导入 TVBox 配置"] = ["匯入 TVBox 設定", "Import TVBox Config"] }
        if t["导演"] == nil { t["导演"] = ["導演", "Director"] }
        if t["展开"] == nil { t["展开"] = ["展開", "More"] }
        if t["已存在"] == nil { t["已存在"] = ["已存在", "Exists"] }
        if t["已搜索 %@ / %@ 个源"] == nil { t["已搜索 %@ / %@ 个源"] = ["已搜尋 %@ / %@ 個源", "Searched %@ / %@ sources"] }
        if t["已跳过 %@ 个安卓插件源"] == nil { t["已跳过 %@ 个安卓插件源"] = ["已略過 %@ 個安卓外掛源", "Skipped %@ Android plugin sources"] }
        if t["已跳过 %@ 个网页嗅探解析（iOS 不支持）"] == nil { t["已跳过 %@ 个网页嗅探解析（iOS 不支持）"] = ["已略過 %@ 個網頁嗅探解析（iOS 不支援）", "Skipped %@ web-sniffing parsers (not supported on iOS)"] }
        if t["当前"] == nil { t["当前"] = ["目前", "Current"] }
        if t["影视"] == nil { t["影视"] = ["影視", "Movies"] }
        if t["影视源"] == nil { t["影视源"] = ["影視源", "VOD Sources"] }
        if t["影视源 %@"] == nil { t["影视源 %@"] = ["影視源 %@", "VOD Source %@"] }
        if t["影视源都已停用"] == nil { t["影视源都已停用"] = ["影視源都已停用", "All VOD sources are disabled"] }
        if t["所有播放内核都无法播放这一集"] == nil { t["所有播放内核都无法播放这一集"] = ["所有播放核心都無法播放這一集", "No player engine could play this episode"] }
        if t["把 %@ 个直播源加到订阅"] == nil { t["把 %@ 个直播源加到订阅"] = ["把 %@ 個直播源加到訂閱", "Add %@ live sources to Playlists"] }
        if t["换线路"] == nil { t["换线路"] = ["換線路", "Switch Source"] }
        if t["接口"] == nil { t["接口"] = ["介面", "API"] }
        if t["接口没有返回内容"] == nil { t["接口没有返回内容"] = ["介面沒有回傳內容", "The API returned nothing"] }
        if t["接口返回的内容无法识别"] == nil { t["接口返回的内容无法识别"] = ["介面回傳的內容無法辨識", "The API response could not be read"] }
        if t["搜索影视"] == nil { t["搜索影视"] = ["搜尋影視", "Search Movies & Shows"] }
        if t["搜索片名、演员"] == nil { t["搜索片名、演员"] = ["搜尋片名、演員", "Search titles or actors"] }
        if t["播放时请求“解析接口地址 + 剧集地址”，支持返回 JSON（url 字段）、m3u8 或含视频地址的网页。"] == nil { t["播放时请求“解析接口地址 + 剧集地址”，支持返回 JSON（url 字段）、m3u8 或含视频地址的网页。"] = ["播放時請求「解析介面網址 + 劇集網址」，支援回傳 JSON（url 欄位）、m3u8 或含影片網址的網頁。", "Requests “parser URL + episode URL” at play time; JSON (url field), m3u8 or a page containing a video URL are supported."] }
        if t["播放线路"] == nil { t["播放线路"] = ["播放線路", "Sources"] }
        if t["播放记录"] == nil { t["播放记录"] = ["播放記錄", "History"] }
        if t["支持 JSON（可带注释）、Base64、图片包装的配置，以及多仓库列表。"] == nil { t["支持 JSON（可带注释）、Base64、图片包装的配置，以及多仓库列表。"] = ["支援 JSON（可含註解）、Base64、圖片包裝的設定，以及多倉庫列表。", "JSON (comments allowed), Base64, image-wrapped configs and multi-repo lists are supported."] }
        if t["支持苹果CMS v10 采集接口（JSON 和 XML，例如 …/api.php/provide/vod/ 或 …/provide/vod/at/xml/）。左滑删除，右滑测速，点按编辑。"] == nil { t["支持苹果CMS v10 采集接口（JSON 和 XML，例如 …/api.php/provide/vod/ 或 …/provide/vod/at/xml/）。左滑删除，右滑测速，点按编辑。"] = ["支援蘋果CMS v10 採集介面（JSON 和 XML，例如 …/api.php/provide/vod/ 或 …/provide/vod/at/xml/）。左滑刪除，右滑測速，點按編輯。", "MacCMS v10 APIs are supported (JSON and XML, e.g. …/api.php/provide/vod/ or …/provide/vod/at/xml/). Swipe left to delete, right to test, tap to edit."] }
        if t["收起"] == nil { t["收起"] = ["收起", "Less"] }
        if t["新增 %@ 个影视源"] == nil { t["新增 %@ 个影视源"] = ["新增 %@ 個影視源", "Added %@ VOD sources"] }
        if t["新增 %@ 个直播订阅"] == nil { t["新增 %@ 个直播订阅"] = ["新增 %@ 個直播訂閱", "Added %@ live playlists"] }
        if t["新增 %@ 个解析接口"] == nil { t["新增 %@ 个解析接口"] = ["新增 %@ 個解析介面", "Added %@ parsers"] }
        if t["最新"] == nil { t["最新"] = ["最新", "Latest"] }
        if t["服务器错误（HTTP %@）"] == nil { t["服务器错误（HTTP %@）"] = ["伺服器錯誤（HTTP %@）", "Server error (HTTP %@)"] }
        if t["来源"] == nil { t["来源"] = ["來源", "Source"] }
        if t["格式"] == nil { t["格式"] = ["格式", "Format"] }
        if t["格式不支持"] == nil { t["格式不支持"] = ["格式不支援", "Unsupported"] }
        if t["正在加载剧集…"] == nil { t["正在加载剧集…"] = ["正在載入劇集…", "Loading episodes…"] }
        if t["正在获取播放地址…"] == nil { t["正在获取播放地址…"] = ["正在取得播放網址…", "Getting stream URL…"] }
        if t["正序"] == nil { t["正序"] = ["正序", "Ascending"] }
        if t["此类源依赖安卓插件，iOS 无法运行"] == nil { t["此类源依赖安卓插件，iOS 无法运行"] = ["此類源依賴安卓外掛，iOS 無法執行", "These sources rely on Android plugins and cannot run on iOS"] }
        if t["此集需要解析，已尝试的解析接口都没能取到播放地址"] == nil { t["此集需要解析，已尝试的解析接口都没能取到播放地址"] = ["此集需要解析，已嘗試的解析介面都沒能取得播放網址", "This episode needs a parser; none of the configured parsers returned a stream URL"] }
        if t["此集需要解析，无法直接播放"] == nil { t["此集需要解析，无法直接播放"] = ["此集需要解析，無法直接播放", "This episode needs a parser and cannot be played directly"] }
        if t["没有可搜索的影视源"] == nil { t["没有可搜索的影视源"] = ["沒有可搜尋的影視源", "No searchable VOD sources"] }
        if t["没有影片"] == nil { t["没有影片"] = ["沒有影片", "No titles"] }
        if t["没有找到这部影片"] == nil { t["没有找到这部影片"] = ["找不到這部影片", "Title not found"] }
        if t["没有更多了"] == nil { t["没有更多了"] = ["沒有更多了", "No more"] }
        if t["没有结果或失败的源"] == nil { t["没有结果或失败的源"] = ["沒有結果或失敗的源", "Sources with no results or errors"] }
        if t["没有识别出 TVBox 配置（内容不是 JSON / Base64 / 图片包装的配置）"] == nil { t["没有识别出 TVBox 配置（内容不是 JSON / Base64 / 图片包装的配置）"] = ["沒有辨識出 TVBox 設定（內容不是 JSON / Base64 / 圖片包裝的設定）", "No TVBox config recognized (not JSON / Base64 / image-wrapped config)"] }
        if t["测试接口"] == nil { t["测试接口"] = ["測試介面", "Test API"] }
        if t["测速中…"] == nil { t["测速中…"] = ["測速中…", "Testing…"] }
        if t["添加影视源"] == nil { t["添加影视源"] = ["新增影視源", "Add VOD Source"] }
        if t["添加苹果CMS（v10）JSON / XML 采集接口，或导入 TVBox 配置里的 CMS 站点。"] == nil { t["添加苹果CMS（v10）JSON / XML 采集接口，或导入 TVBox 配置里的 CMS 站点。"] = ["新增蘋果CMS（v10）JSON / XML 採集介面，或匯入 TVBox 設定裡的 CMS 站點。", "Add a MacCMS (v10) JSON / XML API, or import the CMS sites from a TVBox config."] }
        if t["添加解析接口"] == nil { t["添加解析接口"] = ["新增解析介面", "Add Parser"] }
        if t["清空"] == nil { t["清空"] = ["清空", "Clear"] }
        if t["清空播放记录"] == nil { t["清空播放记录"] = ["清空播放記錄", "Clear History"] }
        if t["清空播放记录？"] == nil { t["清空播放记录？"] = ["清空播放記錄？", "Clear history?"] }
        if t["清除海报缓存"] == nil { t["清除海报缓存"] = ["清除海報快取", "Clear Poster Cache"] }
        if t["源已删除"] == nil { t["源已删除"] = ["源已刪除", "Source deleted"] }
        if t["点播"] == nil { t["点播"] = ["點播", "On Demand"] }
        if t["看到 %@"] == nil { t["看到 %@"] = ["看到 %@", "Watched to %@"] }
        if t["立即播放"] == nil { t["立即播放"] = ["立即播放", "Play"] }
        if t["简介"] == nil { t["简介"] = ["簡介", "Synopsis"] }
        if t["粘贴内容"] == nil { t["粘贴内容"] = ["貼上內容", "Paste"] }
        if t["继续播放 %@"] == nil { t["继续播放 %@"] = ["繼續播放 %@", "Resume %@"] }
        if t["继续观看"] == nil { t["继续观看"] = ["繼續觀看", "Continue Watching"] }
        if t["编辑影视源"] == nil { t["编辑影视源"] = ["編輯影視源", "Edit VOD Source"] }
        if t["自动下一集"] == nil { t["自动下一集"] = ["自動下一集", "Auto Next"] }
        if t["自动播放下一集"] == nil { t["自动播放下一集"] = ["自動播放下一集", "Autoplay Next Episode"] }
        if t["自动识别"] == nil { t["自动识别"] = ["自動辨識", "Auto Detect"] }
        if t["解析 %@"] == nil { t["解析 %@"] = ["解析 %@", "Parser %@"] }
        if t["解析接口"] == nil { t["解析接口"] = ["解析介面", "Parsers"] }
        if t["读取配置"] == nil { t["读取配置"] = ["讀取設定", "Load Config"] }
        if t["还没有影视源"] == nil { t["还没有影视源"] = ["還沒有影視源", "No VOD sources yet"] }
        if t["还没有影视源。点右上角“+”添加苹果CMS接口，或导入 TVBox 配置。"] == nil { t["还没有影视源。点右上角“+”添加苹果CMS接口，或导入 TVBox 配置。"] = ["還沒有影視源。點右上角「+」新增蘋果CMS介面，或匯入 TVBox 設定。", "No VOD sources yet. Tap “+” to add a MacCMS API, or import a TVBox config."] }
        if t["还没有播放记录"] == nil { t["还没有播放记录"] = ["還沒有播放記錄", "No history yet"] }
        if t["还没有收藏"] == nil { t["还没有收藏"] = ["還沒有收藏", "No favorites yet"] }
        if t["这个分类没有影片"] == nil { t["这个分类没有影片"] = ["這個分類沒有影片", "No titles in this category"] }
        if t["这个地址已经添加过了"] == nil { t["这个地址已经添加过了"] = ["這個網址已經新增過了", "This URL has already been added"] }
        if t["这个影视源已被删除"] == nil { t["这个影视源已被删除"] = ["這個影視源已被刪除", "This VOD source was deleted"] }
        if t["这是多仓库列表，选一个仓库"] == nil { t["这是多仓库列表，选一个仓库"] = ["這是多倉庫列表，選一個倉庫", "This is a multi-repo list. Pick a repo"] }
        if t["这部影片没有可播放的剧集"] == nil { t["这部影片没有可播放的剧集"] = ["這部影片沒有可播放的劇集", "No playable episodes"] }
        if t["选集"] == nil { t["选集"] = ["選集", "Episodes"] }
        if t["配置地址"] == nil { t["配置地址"] = ["設定網址", "Config URL"] }
        if t["重新选择"] == nil { t["重新选择"] = ["重新選擇", "Start Over"] }
        if t["需解析"] == nil { t["需解析"] = ["需解析", "Parser"] }
    }
}
