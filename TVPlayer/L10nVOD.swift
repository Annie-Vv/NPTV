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
        if t["播放失败"] == nil { t["播放失败"] = ["播放失敗", "Playback failed"] }
        if t["播放中断"] == nil { t["播放中断"] = ["播放中斷", "Playback interrupted"] }
        if t["播放反复卡顿，源站可能暂时连不上"] == nil { t["播放反复卡顿，源站可能暂时连不上"] = ["播放反覆卡頓，源站可能暫時連不上", "Playback keeps stalling; the source server may be unreachable right now"] }
        if t["页面里没找到能播放的视频地址"] == nil { t["页面里没找到能播放的视频地址"] = ["頁面裡沒找到能播放的影片位址", "No playable video address found on the page"] }
        if t["换源搜索同名"] == nil { t["换源搜索同名"] = ["換源搜尋同名", "Search other sources"] }
        if t["源站文件已失效（%@）"] == nil { t["源站文件已失效（%@）"] = ["源站檔案已失效（%@）", "File removed at the source (%@)"] }
        if t["这一集在源站已失效（所有线路 404），请换其他源搜索"] == nil { t["这一集在源站已失效（所有线路 404），请换其他源搜索"] = ["這一集在源站已失效（所有線路 404），請換其他源搜尋", "This episode has been removed at the source (404 on every line). Try searching other sources."] }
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
        // v1.8.1
        if t["TLS 失败"] == nil { t["TLS 失败"] = ["TLS 失敗", "TLS failed"] }
        if t["jar / js 爬虫只能在安卓上运行。要在 iOS 上看这些站点，需要一台运行爬虫的服务器（把它们转成 type 4 远程接口）。"] == nil { t["jar / js 爬虫只能在安卓上运行。要在 iOS 上看这些站点，需要一台运行爬虫的服务器（把它们转成 type 4 远程接口）。"] = ["jar / js 爬蟲只能在 Android 上執行。要在 iOS 上看這些站點，需要一台執行爬蟲的伺服器（把它們轉成 type 4 遠端介面）。", "jar / js spiders only run on Android. To use these sites on iOS you need a server that runs the spiders (exposing them as type 4 remote APIs)."] }
        if t["jar 插件"] == nil { t["jar 插件"] = ["jar 外掛", "jar plugins"] }
        if t["“不支持搜索”的源仍可浏览，已自动不参与全局搜索。超时可能只是网络临时不好，删除前可再检测一次。"] == nil { t["“不支持搜索”的源仍可浏览，已自动不参与全局搜索。超时可能只是网络临时不好，删除前可再检测一次。"] = ["「不支援搜尋」的源仍可瀏覽，已自動不參與全域搜尋。逾時可能只是網路暫時不好，刪除前可再檢測一次。", "Sources marked “no search” can still be browsed; they were removed from global search. Timeouts may be temporary — check again before deleting."] }
        if t["一键检测"] == nil { t["一键检测"] = ["一鍵檢測", "Check All"] }
        if t["不支持搜索"] == nil { t["不支持搜索"] = ["不支援搜尋", "No search"] }
        if t["其中 %@ 个由插件站点转换为苹果CMS接口，%@ 个远程爬虫（type 4）"] == nil { t["其中 %@ 个由插件站点转换为苹果CMS接口，%@ 个远程爬虫（type 4）"] = ["其中 %@ 個由外掛站點轉換為蘋果CMS介面，%@ 個遠端爬蟲（type 4）", "%@ converted from plugin sites to CMS APIs, %@ remote spiders (type 4)"] }
        if t["删除"] == nil { t["删除"] = ["刪除", "Delete"] }
        if t["删除 %@ 个失效源？"] == nil { t["删除 %@ 个失效源？"] = ["刪除 %@ 個失效源？", "Delete %@ broken sources?"] }
        if t["删除失效源"] == nil { t["删除失效源"] = ["刪除失效源", "Delete Broken Sources"] }
        if t["失效"] == nil { t["失效"] = ["失效", "Broken"] }
        if t["安全连接失败（TLS）"] == nil { t["安全连接失败（TLS）"] = ["安全連線失敗（TLS）", "Secure connection failed (TLS)"] }
        if t["导入苹果CMS站点（type 0 / 1、实际是CMS接口的 type 3）、远程爬虫站点（type 4）和解析接口；jar / js 插件站点 iOS 无法运行，会被跳过。"] == nil { t["导入苹果CMS站点（type 0 / 1、实际是CMS接口的 type 3）、远程爬虫站点（type 4）和解析接口；jar / js 插件站点 iOS 无法运行，会被跳过。"] = ["匯入蘋果CMS站點（type 0 / 1、實際是CMS介面的 type 3）、遠端爬蟲站點（type 4）和解析介面；jar / js 外掛站點 iOS 無法執行，會被略過。", "Imports Apple CMS sites (type 0 / 1, and type 3 sites that are really CMS APIs), remote spider sites (type 4) and parsers; jar / js plugin sites can't run on iOS and are skipped."] }
        if t["所有线路都无法播放这一集（%@）"] == nil { t["所有线路都无法播放这一集（%@）"] = ["所有線路都無法播放這一集（%@）", "No line could play this episode (%@)"] }
        if t["接口不支持搜索"] == nil { t["接口不支持搜索"] = ["介面不支援搜尋", "This API doesn't support search"] }
        if t["接口不支持搜索，已自动关闭它的搜索"] == nil { t["接口不支持搜索，已自动关闭它的搜索"] = ["介面不支援搜尋，已自動關閉它的搜尋", "No search support — search turned off for it"] }
        if t["接口返回网页（地址可能已失效）"] == nil { t["接口返回网页（地址可能已失效）"] = ["介面回傳網頁（網址可能已失效）", "API returned a web page (URL may be dead)"] }
        if t["检测中…"] == nil { t["检测中…"] = ["檢測中…", "Checking…"] }
        if t["检测结果"] == nil { t["检测结果"] = ["檢測結果", "Check Results"] }
        if t["线路 %@ 不可用，已切换到 %@"] == nil { t["线路 %@ 不可用，已切换到 %@"] = ["線路 %@ 無法使用，已切換到 %@", "Line %@ unavailable, switched to %@"] }
        if t["返回网页"] == nil { t["返回网页"] = ["回傳網頁", "Web page"] }
        if t["远程爬虫"] == nil { t["远程爬虫"] = ["遠端爬蟲", "Remote"] }
        if t["远程爬虫没有返回播放地址"] == nil { t["远程爬虫没有返回播放地址"] = ["遠端爬蟲沒有回傳播放網址", "The remote spider returned no playback URL"] }
        if t["自动跳过插播广告"] == nil { t["自动跳过插播广告"] = ["自動跳過插播廣告", "Skip Inserted Ads"] }
        if t["线路 %@ 较慢，已切换到更快的 %@"] == nil { t["线路 %@ 较慢，已切换到更快的 %@"] = ["線路 %@ 較慢，已切換到更快的 %@", "Line %@ is slow, switched to faster %@"] }
        if t["预检不通过：%@"] == nil { t["预检不通过：%@"] = ["預檢未通過：%@", "Preflight failed: %@"] }
        // 应用内更新下载
        if t["下载完成 → 选择 LCSign → 更新工作区 → 签名安装"] == nil { t["下载完成 → 选择 LCSign → 更新工作区 → 签名安装"] = ["下載完成 → 選擇 LCSign → 更新工作區 → 簽名安裝", "When done → choose LCSign → Update Workspace → Sign & Install"] }
        if t["复制下载链接"] == nil { t["复制下载链接"] = ["複製下載連結", "Copy Download Link"] }
        if t["下载链接已复制"] == nil { t["下载链接已复制"] = ["下載連結已複製", "Download link copied"] }
        if t["正在选择最快的下载线路…"] == nil { t["正在选择最快的下载线路…"] = ["正在選擇最快的下載線路…", "Finding the fastest download route…"] }
        if t["正在校验安装包…"] == nil { t["正在校验安装包…"] = ["正在校驗安裝包…", "Verifying package…"] }
        if t["打开分享，选择 LCSign"] == nil { t["打开分享，选择 LCSign"] = ["打開分享，選擇 LCSign", "Open Share Sheet, choose LCSign"] }
        if t["线路：%@"] == nil { t["线路：%@"] = ["線路：%@", "Route: %@"] }
        if t["下载失败，请检查网络后重试"] == nil { t["下载失败，请检查网络后重试"] = ["下載失敗，請檢查網路後重試", "Download failed. Check your network and try again"] }
        if t["在浏览器中下载"] == nil { t["在浏览器中下载"] = ["在瀏覽器中下載", "Download in Browser"] }
        if t["无法保存安装包"] == nil { t["无法保存安装包"] = ["無法儲存安裝包", "Couldn't save the package"] }
        if t["%@ 太慢，换线路"] == nil { t["%@ 太慢，换线路"] = ["%@ 太慢，換線路", "%@ is too slow, switching route"] }
        if t["安装包不完整"] == nil { t["安装包不完整"] = ["安裝包不完整", "Package is incomplete"] }
        if t["安装包大小不对"] == nil { t["安装包大小不对"] = ["安裝包大小不對", "Package size mismatch"] }
        if t["无法读取安装包"] == nil { t["无法读取安装包"] = ["無法讀取安裝包", "Couldn't read the package"] }
        if t["下载到的不是安装包"] == nil { t["下载到的不是安装包"] = ["下載到的不是安裝包", "Downloaded file is not a package"] }
        if t["安装包校验失败"] == nil { t["安装包校验失败"] = ["安裝包校驗失敗", "Package checksum mismatch"] }
        if t["线路返回网页"] == nil { t["线路返回网页"] = ["線路回傳網頁", "Route returned a web page"] }
        if t["无效响应"] == nil { t["无效响应"] = ["無效回應", "Invalid response"] }
        // 1.9.0
        if t["已跳过广告 %@ 秒"] == nil { t["已跳过广告 %@ 秒"] = ["已跳過廣告 %@ 秒", "Skipped a %@ s ad", "広告を %@ 秒スキップしました", "광고 %@초를 건너뛰었습니다", "Publicité de %@ s ignorée", "%@ s Werbung übersprungen", "Anuncio de %@ s omitido", "Anúncio de %@ s pulado", "Реклама (%@ с) пропущена", "Pubblicità di %@ s saltata", "تم تخطي إعلان مدته %@ ث", "ข้ามโฆษณา %@ วินาทีแล้ว", "Đã bỏ qua quảng cáo %@ giây", "Iklan %@ detik dilewati"] }
        if t["直播和影视共用这个设置。"] == nil { t["直播和影视共用这个设置。"] = ["直播和影視共用這個設定。", "Live TV and VOD share this setting.", "ライブとビデオで共通の設定です。", "라이브와 VOD에 공통으로 적용됩니다.", "Ce réglage s’applique au direct et à la VOD.", "Gilt für Live-TV und Videos gleichermaßen.", "Este ajuste se aplica a TV en directo y a vídeos.", "Esta opção vale para TV ao vivo e vídeos.", "Настройка общая для ТВ и видео.", "Vale sia per la TV in diretta sia per i video.", "يُطبَّق هذا الإعداد على البث المباشر والفيديو.", "ใช้การตั้งค่านี้ร่วมกันทั้งทีวีสดและวิดีโอ", "Cài đặt này dùng chung cho truyền hình trực tiếp và video.", "Pengaturan ini berlaku untuk TV langsung dan video."] }
        if t["无法写入文件"] == nil { t["无法写入文件"] = ["無法寫入檔案", "Couldn't write file"] }
        // 2.5.0 影视源
        if t["配置订阅"] == nil { t["配置订阅"] = ["配置訂閱", "Config Subscriptions"] }
        if t["立即同步"] == nil { t["立即同步"] = ["立即同步", "Sync Now"] }
        if t["自动同步"] == nil { t["自动同步"] = ["自動同步", "Auto Sync"] }
        if t["追剧更新提醒"] == nil { t["追剧更新提醒"] = ["追劇更新提醒", "New Episode Alerts"] }
        if t["追剧更新"] == nil { t["追剧更新"] = ["追劇更新", "New Episode"] }
        if t["《%@》更新到第%@集"] == nil { t["《%@》更新到第%@集"] = ["《%@》更新到第%@集", "“%@” now has episode %@"] }
        if t["下载"] == nil { t["下载"] = ["下載", "Downloads"] }
        if t["下载全部 %@ 集"] == nil { t["下载全部 %@ 集"] = ["下載全部 %@ 集", "Download all %@ episodes"] }
        if t["下载当前集"] == nil { t["下载当前集"] = ["下載目前這集", "Download current episode"] }
        if t["下载这一集"] == nil { t["下载这一集"] = ["下載這一集", "Download this episode"] }
        if t["删除下载"] == nil { t["删除下载"] = ["刪除下載", "Delete download"] }
        if t["已用空间"] == nil { t["已用空间"] = ["已用空間", "Storage used"] }
        if t["离线"] == nil { t["离线"] = ["離線", "Offline"] }
        if t["等待下载"] == nil { t["等待下载"] = ["等待下載", "Waiting"] }
        if t["正在解析地址…"] == nil { t["正在解析地址…"] = ["正在解析位址…", "Resolving address…"] }
        if t["已下载"] == nil { t["已下载"] = ["已下載", "Downloaded"] }
        if t["下载失败"] == nil { t["下载失败"] = ["下載失敗", "Download failed"] }
        if t["已暂停 · %@%%"] == nil { t["已暂停 · %@%%"] = ["已暫停 · %@%%", "Paused · %@%%"] }
        if t["下载（%@ 个进行中）"] == nil { t["下载（%@ 个进行中）"] = ["下載（%@ 個進行中）", "Downloads (%@ active)"] }
        if t["还没有下载。在影片详情里点「下载」。"] == nil { t["还没有下载。在影片详情里点「下载」。"] = ["還沒有下載。在影片詳情裡點「下載」。", "No downloads yet. Tap “Downloads” on a title's page."] }
        if t["这一集的地址无法下载"] == nil { t["这一集的地址无法下载"] = ["這一集的位址無法下載", "This episode's address can't be downloaded"] }
        if t["播放列表里没有分片"] == nil { t["播放列表里没有分片"] = ["播放清單裡沒有分片", "The playlist has no segments"] }
        if t["不支持这种加密方式（只支持 AES-128）"] == nil { t["不支持这种加密方式（只支持 AES-128）"] = ["不支援這種加密方式（只支援 AES-128）", "Unsupported encryption (AES-128 only)"] }
        if t["解密密钥无效"] == nil { t["解密密钥无效"] = ["解密金鑰無效", "Invalid decryption key"] }
        if t["分片解密失败"] == nil { t["分片解密失败"] = ["分片解密失敗", "Segment decryption failed"] }
        if t["豆瓣热门"] == nil { t["豆瓣热门"] = ["豆瓣熱門", "Douban Trending"] }
        if t["热门电影"] == nil { t["热门电影"] = ["熱門電影", "Hot Movies"] }
        if t["热门剧集"] == nil { t["热门剧集"] = ["熱門劇集", "Hot Series"] }
        if t["热门榜加载失败，点此重试"] == nil { t["热门榜加载失败，点此重试"] = ["熱門榜載入失敗，點此重試", "Couldn't load trending, tap to retry"] }
        if t["当前页筛选"] == nil { t["当前页筛选"] = ["目前頁篩選", "Filter this page"] }
        if t["类型"] == nil { t["类型"] = ["類型", "Genre"] }
        if t["年份"] == nil { t["年份"] = ["年份", "Year"] }
        if t["地区"] == nil { t["地区"] = ["地區", "Region"] }
        if t["参与换源搜索同名"] == nil { t["参与换源搜索同名"] = ["參與換源搜尋同名", "Include in other-source search"] }
        if t["参与快速搜索"] == nil { t["参与快速搜索"] = ["參與快速搜尋", "Include in quick search"] }
        if t["高级（TVBox 站点参数）"] == nil { t["高级（TVBox 站点参数）"] = ["進階（TVBox 站點參數）", "Advanced (TVBox site options)"] }
    }
}
