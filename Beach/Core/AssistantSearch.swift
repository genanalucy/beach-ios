import Foundation

enum AssistantSearch {
    static func parse(_ text: String, previous: [String:String], year: Int) -> [String:String] {
        let q = text.lowercased().replacingOccurrences(of: " ", with: "")
        func has(_ words: String...) -> Bool { words.contains { q.contains($0) } }
        var result = has("重新", "重置", "清空", "新搜索") ? [:] : previous
        var recognized = result != previous || has("不限", "全部", "所有")
        func set(_ key: String, _ value: String?) { result[key] = value; recognized = true }
        if has("没看完", "未看完", "继续观看") { set("state","unfinished") }
        else if has("没看", "未看", "未播放", "没播放", "没播过", "未观看") { set("state","fresh") }
        else if has("已看完", "看完了") { set("state","seen") }
        else if has("看过", "已看", "观看记录") { set("state","history") }
        if has("收藏", "喜欢的") { set("scope","favorite") }
        if has("稍后看", "待看") { set("scope","later") }
        if has("不限观看", "看没看都", "是否看过都") { set("state",nil) }
        if has("关注") { set("follow",has("只看关注", "只要关注", "只看我关注") ? "only" : "first") }
        if has("推荐","猜你喜欢","按偏好", "生成片单") { set("suggest","1") }
        if has("字幕") { set("quick",has("不限字幕", "字幕不限") ? nil : "subtitle") }
        if has("横屏") { set("orient","横屏") }
        if has("竖屏") { set("orient","竖屏") }
        if has("strm") { set("medium","strm") }
        if has("本地文件") { set("medium","file") }
        if has("4k","超高清","2160") { set("minHeight","2160") }
        else if has("1080","高清") { set("minHeight","1080") }
        else if has("720p") { set("minHeight","720") }
        if has("清晰度不限","不限清晰度","不限分辨率") { set("minHeight",nil) }
        if has("短片") { set("length","short") }
        if has("长片","两小时以上") { set("length","feature") }
        if has("评分最高","高分","按评分") { set("sort","rating") }
        else if has("最新","新上映","发行日期") { set("sort","release") }
        else if has("最长","按时长") { set("sort","dur") }
        else if has("随机","换一批") { set("sort","random"); set("seed",String(Int.random(in: 1...100000))) }
        if let match = q.range(of: #"(?:近|过去)[一两二三四五六七八九十0-9]+年"#, options: .regularExpression) {
            let raw = String(q[match]).replacingOccurrences(of:"过去",with:"").replacingOccurrences(of:"近",with:"").dropLast()
            let chinese = ["一":1,"两":2,"二":2,"三":3,"四":4,"五":5,"六":6,"七":7,"八":8,"九":9,"十":10]
            if let count = Int(raw) ?? chinese[String(raw)], (1...100).contains(count) {
                set("minYear",String(year - count + 1))
                set("year",nil)
            }
        } else if has("今年", "去年", "前年") {
            set("minYear",nil)
            set("year",String(year - (has("去年") ? 1 : has("前年") ? 2 : 0)))
        } else if let match = q.range(of: #"(?:19|20)[0-9]{2}年"#, options: .regularExpression) {
            set("minYear",nil)
            set("year",String(q[match].prefix(4)))
        }
        if has("不限年份", "年份不限", "所有年份") { set("year",nil); set("minYear",nil) }
        if let quoted = text.range(of: #"[「“《"][^」”》"]+[」”》"]"#, options: .regularExpression) {
            set("q",String(text[quoted].dropFirst().dropLast()))
        } else if !recognized {
            let phrase = text.replacingOccurrences(of: #"^(?:请|帮我|找找|找|搜索|只看|我想看|想看)+"#,
                                                    with: "", options: .regularExpression)
            set("q",phrase.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return result
    }

    static func merge(_ response: String, into parsed: [String:String]) throws -> [String:String] {
        guard let start = response.firstIndex(of: "{"), let end = response.lastIndex(of: "}"), start < end,
              let fields = try? JSONDecoder().decode([String:String].self, from: Data(response[start...end].utf8))
        else { throw BeachError("模型未返回可用的筛选条件。") }
        let allowed = ["q","state","scope","minYear","year","minHeight","quick","follow","sort","suggest","orient"]
        var filters = parsed
        for (key, value) in fields where allowed.contains(key) && value.count <= 100 {
            filters[key] = value.isEmpty ? nil : value
        }
        return filters
    }
}

extension EmbyStore {
    func assistantResults(_ filters: [String:String], offset: Int) -> LibraryPage {
        let minYear = Int(filters["minYear"] ?? "") ?? 0
        let minHeight = Int(filters["minHeight"] ?? "") ?? 0
        let followed = Set(local.personal.follows.filter { $0.kind == "actor" }.map(\.name))
        let preferred = filters["follow"]
        let unfinished = filters["state"] == "unfinished"
        let recommend = filters["suggest"] == "1"
        if !recommend && minHeight == 0 && minYear == 0 && preferred == nil && !unfinished {
            return browse(filters, offset: offset, limit: 20)
        }
        let source = browse(filters, offset: 0, limit: cards.count).items
        var rows = source.filter { film in
            let height = max(film.height ?? 0, film.playbackSources.compactMap(\.height).max() ?? 0)
            if height < minHeight || (Int(filmYear(film)) ?? 0) < minYear { return false }
            if unfinished && (!hasHistory(film) || watched(film)) { return false }
            return preferred != "only" || !followed.isDisjoint(with: film.performers)
        }
        if recommend {
            let permitted = Set(rows.map(\.id))
            rows = suggestions(seed: 0, limit: cards.count, offset: 0).items.filter { permitted.contains($0.id) }
        }
        if preferred == "first" && !followed.isEmpty {
            rows = rows.filter { !followed.isDisjoint(with: $0.performers) }
                + rows.filter { followed.isDisjoint(with: $0.performers) }
        }
        let start = min(max(0, offset), rows.count)
        return LibraryPage(items: Array(rows.dropFirst(start).prefix(20)), hasMore: start+20 < rows.count)
    }
}
