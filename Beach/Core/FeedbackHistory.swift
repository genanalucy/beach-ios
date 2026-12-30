import Foundation
import Observation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum FeedbackPhase: String, Codable, CaseIterable {
    case processing, queued, needsInfo, completed
}

struct FeedbackRecord: Codable, Identifiable {
    let id: UUID
    let title: String
    let created: Date
    var number: Int?
    var updated: Date?
    var phase: FeedbackPhase = .queued
    var comments = 0
    var unread = false

    var url: URL? {
        number.map { IssueFeedback.issuesURL.appendingPathComponent(String($0)) }
    }
}

struct FeedbackComment: Decodable, Identifiable {
    struct Author: Decodable { let login: String }
    let id: Int
    let user: Author?
    let body: String
    let createdAt: Date
    let issueUrl: URL

    var text: String {
        var lines = body.components(separatedBy: .newlines)
        while lines.last?.isEmpty == true { lines.removeLast() }
        let prefix = "<!-- beach-comment:"
        if let last = lines.last, last.hasPrefix(prefix), last.hasSuffix(" -->"),
           UUID(uuidString: String(last.dropFirst(prefix.count).dropLast(4))) != nil {
            lines.removeLast()
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct PublicFeedbackIssue: Decodable {
    struct Label: Decodable { let name: String }
    struct User: Decodable { let login: String }
    struct PullRequest: Decodable {}

    let number: Int
    let htmlUrl: URL
    let pullRequest: PullRequest?
    let state: String
    let updatedAt: Date
    let comments: Int
    let body: String?
    let labels: [Label]
    let assignees: [User]

    var isIssue: Bool {
        pullRequest == nil && number > 0 && (state == "open" || state == "closed")
            && htmlUrl == IssueFeedback.issuesURL.appendingPathComponent(String(number))
    }

    var phase: FeedbackPhase {
        if state == "closed" { return .completed }
        let names = Set(labels.map { $0.name.lowercased().replacingOccurrences(of: " ", with: "-") })
        if !names.isDisjoint(with: ["待补充", "needs-info", "needs-more-info", "awaiting-response"]) { return .needsInfo }
        if !assignees.isEmpty || !names.isDisjoint(with: ["处理中", "in-progress"]) { return .processing }
        return .queued
    }

    func matches(_ id: UUID) -> Bool {
        let marker = "<!-- beach-feedback:\(id.uuidString) -->".lowercased()
        return body?.split(whereSeparator: \.isNewline).contains {
            $0.trimmingCharacters(in: .whitespaces).lowercased() == marker
        } == true
    }
}

@MainActor @Observable
final class FeedbackHistory {
    static let shared = FeedbackHistory()
    private static let key = "beach.feedback.history.v1"
    private static let endpoint = "https://api.github.com/repos/genanalucy/beach-releases/issues"
    private let defaults: UserDefaults
    private let request: (URL) async throws -> Data
    private(set) var records: [FeedbackRecord]
    private(set) var refreshing = false
    private(set) var error: String?
    var unreadCount: Int { records.filter(\.unread).count }

    init(defaults: UserDefaults = .standard, request: ((URL) async throws -> Data)? = nil) {
        self.defaults = defaults
        self.request = request ?? Self.fetch
        records = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([FeedbackRecord].self, from: $0) } ?? []
    }

    func remember(id: UUID, title: String, number: Int? = nil) {
        if let index = records.firstIndex(where: { $0.id == id }) {
            guard let number, number > 0, records[index].number == nil else { return }
            records[index].number = number
        } else {
            records.insert(FeedbackRecord(id: id, title: String(title.prefix(100)), created: Date(), number: number), at: 0)
        }
        save()
    }

    func comments(number: Int, page: Int) async throws -> [FeedbackComment] {
        guard number > 0, page > 0, records.contains(where: { $0.number == number }) else {
            throw BeachError("找不到对应的本机反馈。")
        }
        let issue = "\(Self.endpoint)/\(number)"
        let url = URL(string: "\(issue)/comments?per_page=100&page=\(page)")!
        let data = try await request(url)
        try Task.checkCancellation()
        return try decoder.decode([FeedbackComment].self, from: data).filter { $0.issueUrl.absoluteString == issue }
    }

    func markRead(_ id: UUID? = nil) {
        for index in records.indices where id == nil || records[index].id == id {
            records[index].unread = false
        }
        save()
    }

    func remove(_ id: UUID) {
        records.removeAll { $0.id == id }
        save()
    }

    func refresh() async {
        guard !refreshing, !records.isEmpty else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let url = URL(string: Self.endpoint + "?state=all&sort=updated&direction=desc&per_page=100")!
            let data = try await request(url)
            let issues = try decoder.decode([PublicFeedbackIssue].self, from: data).filter(\.isIssue)
            try Task.checkCancellation()
            for index in records.indices {
                let record = records[index]
                let candidates = issues.filter { issue in
                    if let number = record.number { return issue.number == number }
                    return issue.matches(record.id)
                }
                // A copied marker can match more than one issue. Let the user disambiguate by number.
                if candidates.count == 1, let issue = candidates.first {
                    apply(issue, at: index)
                }
            }
            error = nil
            save()
        } catch {
            if !Task.isCancelled { self.error = (error as? BeachError)?.message ?? "暂时无法更新反馈进度。" }
        }
    }

    func verify(_ id: UUID, number: Int) async throws {
        guard number > 0 else { throw BeachError("请输入有效的 Issue 编号。") }
        let data = try await request(URL(string: "\(Self.endpoint)/\(number)")!)
        let issue = try decoder.decode(PublicFeedbackIssue.self, from: data)
        try Task.checkCancellation()
        guard issue.isIssue, issue.number == number, let index = records.firstIndex(where: { $0.id == id }),
              records[index].number.map({ $0 == number }) ?? issue.matches(id)
        else { throw BeachError("该 Issue 与本机反馈的标记不匹配。") }
        apply(issue, at: index)
        save()
    }

    private func apply(_ issue: PublicFeedbackIssue, at index: Int) {
        guard issue.updatedAt >= (records[index].updated ?? .distantPast) else { return }
        var record = records[index]
        if record.updated != issue.updatedAt || record.comments != issue.comments || record.phase != issue.phase {
            record.unread = true
        }
        record.number = issue.number
        record.updated = issue.updatedAt
        record.comments = issue.comments
        record.phase = issue.phase
        records[index] = record
    }

    private func save() {
        if let data = try? JSONEncoder().encode(records) { defaults.set(data, forKey: Self.key) }
    }

    private var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    private static func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("Beach-iOS", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return data
        case 403, 429: throw BeachError("GitHub 暂时限制了请求，请稍后重试。")
        case 404: throw BeachError("未找到该公开 Issue。")
        default: throw BeachError("无法从 GitHub 获取反馈进度。")
        }
    }
}
