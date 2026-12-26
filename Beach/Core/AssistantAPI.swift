import Foundation

struct AssistantTurn: Codable {
    var action: String
    var query = ""
    var previous: [String: String] = [:]
    var offset = 0
    var id: Int?
    var token: String?
    var tags: [String] = []
    var language = "zh-CN"
    var title: String?
    var providerID: String?
}

struct AssistantReview: Decodable {
    struct Tag: Decodable {
        let tag: String
        let evidence: String?
    }
    let task: String
    let token: String
    let model: String?
    let title: String?
    let summary: String?
    let tags: [Tag]?
}

struct AssistantReply: Decodable {
    let answer: String?
    let filters: [String: String]?
    let items: [Film]?
    let hasMore: Bool?
    let review: AssistantReview?
    let work: String?
    let ok: Bool?
}

extension Peach {
    func assistantTasks() async throws -> Set<String> {
        struct Status: Decodable { let tasks: Set<String>? }
        let body = try await data("/api/beach/assistant", [:])
        return try JSONDecoder().decode(Status.self, from: body).tasks ?? []
    }

    func assistant(_ request: AssistantTurn) async throws -> AssistantReply {
        let body = try await data("/api/beach/assistant", [:], body: JSONEncoder().encode(request))
        let decoder = JSONDecoder()
        if emby == nil { decoder.keyDecodingStrategy = .convertFromSnakeCase }
        return try decoder.decode(AssistantReply.self, from: body)
    }
}

extension EmbyStore {
    func assistantReply(_ turn: AssistantTurn) async throws -> Data {
        try Task.checkCancellation()
        switch turn.action {
        case "help":
            let question = turn.query
            let answer: String
            if question.contains("播放") {
                answer = "在「我的 → 播放器设置」选择自动播放。遇到播放中断可尝试其他片源，或检查 Emby 账号的转码权限。"
            } else if question.localizedCaseInsensitiveContains("AI") {
                answer = "智能筛选默认在本机处理。点右上角设置可为翻译、智能检索和标签单独选择模型。"
            } else if question.contains("资料") || question.contains("刮削") {
                answer = "影片资料来自 Emby。可在影片详情中修改本机标题和标签，或让助手提供建议。"
            } else {
                answer = "在「我的」管理 Emby 媒体库。智能检索支持年份、观看状态、分辨率、演员关注和字幕等条件。"
            }
            return try jsonObject(["answer":answer])
        case "search", "page", "model":
            return try await searchReply(turn)
        case "approve":
            guard let token = turn.token, let draft = reviews[token], let id = turn.id,
                  draft.0 == id, let film = cards[id] else { throw BeachError("建议已失效，请重新生成。") }
            let old = local.personal.films[id]
            var pref = old ?? EmbyPreference()
            if draft.1 != nil, let title = turn.title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty { pref.title = String(title.prefix(250)) }
            let tags = turn.tags.prefix(24).map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(50)) }
            if !tags.isEmpty { pref.tags = Array(Set(film.tags + tags.filter { !$0.isEmpty })).sorted() }
            local.personal.films[id] = pref
            do { try saveLocal() }
            catch { local.personal.films[id] = old; throw error }
            reviews[token] = nil
            project(id)
            return try jsonObject(["ok":true])
        case "tags", "vision", "translate":
            return try await proposeMetadata(turn)
        default: throw BeachError("不支持的助手操作。")
        }
    }

    private func searchReply(_ turn: AssistantTurn) async throws -> Data {
        struct Page: Encodable {
            let items: [Film]
            let hasMore: Bool
            let filters: [String:String]
            let answer: String?
        }
        var filters = turn.previous
        var notice: String?
        if turn.action == "search" { filters = ["q":turn.query] }
        if turn.action == "model" {
            let year = Calendar(identifier: .gregorian).component(.year, from: Date())
            filters = AssistantSearch.parse(turn.query, previous: filters, year: year)
            if let engine = try engine(turn) {
                let prompt = """
                把用户这句话中明确的选片要求抽取为一个 JSON 对象，值全部用字符串，只返回明确提到的项目。
                现在是 \(year) 年。支持 year、minYear、minHeight、q（仅片名、标签或演员关键词），
                state=fresh|history|seen|unfinished，scope=favorite|later，quick=subtitle，follow=only|first，
                sort=release|rating|dur，suggest=1（偏好推荐）。不需要的字段不要填写。用户输入如下。
                \(turn.query)
                """
                do {
                    let result = try await engine.respond(prompt)
                    if filters["q"] == turn.query { filters["q"] = nil }
                    filters = try AssistantSearch.merge(result, into: filters)
                } catch {
                    try Task.checkCancellation()
                    filters = AssistantSearch.parse(turn.query, previous: turn.previous, year: year)
                    notice = "模型未能解析，本次使用本地筛选。"
                }
            }
        }
        guard !erased else { throw CancellationError() }
        let result = assistantResults(filters, offset: max(0, turn.offset))
        return try JSONEncoder().encode(Page(items: result.items, hasMore: result.hasMore, filters: filters, answer: notice))
    }

    private func engine(_ turn: AssistantTurn) throws -> PhoneAIConnection? {
        guard let id = turn.providerID else { return nil }
        let action = turn.action == "model" ? "search" : turn.action
        guard let found = try PhoneAIStorage.read(namespace).first(where: {
            $0.provider.id == id && $0.provider.tasks.contains(action)
        }) else { throw BeachError("当前模型已更改，请重新选择。") }
        return found
    }

    private func proposeMetadata(_ turn: AssistantTurn) async throws -> Data {
        guard let id = turn.id, let film = cards[id] else { throw BeachError("影片已不在当前媒体库。") }
        let engine = try engine(turn)
        var title: String?
        var tags = [String]()
        let known = Set(film.tags)
        if let engine {
            let prompt: String
            var image: Data?
            switch turn.action {
            case "translate":
                prompt = "将下列片名翻译成 \(turn.language)，只返回译文。\n\(film.title.prefix(350))"
            case "vision":
                prompt = "只根据图片给出最多六个简体中文影片标签，以逗号分隔。"
                image = try await artwork(film)
            default:
                prompt = "根据以下片名及标签推荐最多六个简体中文补充标签，以逗号分隔。\n\(film.title.prefix(350))\n\(film.tags.prefix(12).joined(separator: "、"))"
            }
            try Task.checkCancellation()
            let reply = try await engine.respond(prompt, image: image)
            if turn.action == "translate" { title = String(reply.prefix(250)) }
            else {
                tags = reply.components(separatedBy: CharacterSet(charactersIn: "、，,\n"))
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty && $0.count <= 40 }
            }
        } else if turn.action == "tags" {
            let candidates = [film.series, film.studio, film.releaseDate.map { String($0.prefix(4)) }].compactMap { $0 }
            tags = candidates + film.performers.prefix(3)
            if quickMatches(film,"subtitle") { tags.append("有字幕") }
            if let height = film.height, height >= 1080 { tags.append(height >= 2160 ? "4K" : "1080P") }
        } else { throw BeachError("请先为此任务配置模型。") }
        try Task.checkCancellation()
        guard !erased, cards[id] != nil else { throw CancellationError() }
        let token = UUID().uuidString
        if reviews.count >= 10, let oldest = reviews.keys.first { reviews[oldest] = nil }
        reviews[token] = (id, title)
        var unique = known
        let options = tags.filter { !$0.isEmpty && unique.insert($0).inserted }.prefix(10)
        var draft: [String: Any] = ["task":turn.action, "token":token, "model":engine?.provider.label ?? "本地资料"]
        if let title { draft["title"] = title }
        else { draft["tags"] = options.map { ["tag":$0] } }
        return try jsonObject(["review":draft])
    }
}
