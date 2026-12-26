import Foundation

struct IssueFeedback {
    static let issuesURL = URL(string: "https://github.com/genanalucy/beach-releases/issues")!

    enum Kind: String, CaseIterable {
        case problem = "问题反馈"
        case suggestion = "优化建议"

        var placeholder: String {
            switch self {
            case .problem: return "请描述遇到的问题：在哪个页面、做了什么操作、看到了什么…"
            case .suggestion: return "希望改进什么？说说使用场景和期望的效果…"
            }
        }
    }

    struct Draft: Identifiable {
        let url: URL
        let bodyToCopy: String?
        var id: URL { url }
    }

    let title: String
    let details: String
    let versions: String
    private let trackingID: UUID?

    init(title: String, details: String, appVersion: String, iosVersion: String, trackingID: UUID? = nil) {
        self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.details = details.trimmingCharacters(in: .whitespacesAndNewlines)
        versions = "Beach \(appVersion) · iOS \(iosVersion)"
        self.trackingID = trackingID
    }

    init(kind: Kind, description: String, appVersion: String, iosVersion: String, id: UUID) {
        let text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = text.prefix { !$0.isNewline }.unicodeScalars.prefix(70)
        let title = text.isEmpty ? "【\(kind.rawValue)】图片或视频反馈" : "【\(kind.rawValue)】\(String(summary))"
        self.init(title: title, details: text, appVersion: appVersion, iosVersion: iosVersion, trackingID: id)
    }

    var body: String {
        let text = details.isEmpty ? versions : "\(details)\n\n---\n\(versions)"
        guard let trackingID else { return text }
        return text + "\n\n<!-- beach-feedback:\(trackingID.uuidString) -->\n\n"
    }
    var titleTooLong: Bool { title.unicodeScalars.count > 100 }

    // Attachments are selected in GitHub's editor, so a screenshot report only needs a title here.
    func draft(withAttachments: Bool) -> Draft? {
        guard !title.isEmpty, !titleTooLong, withAttachments || !details.isEmpty else { return nil }
        if let url = newIssueURL(includeBody: true) {
            return Draft(url: url, bodyToCopy: nil)
        }
        guard let url = newIssueURL(includeBody: false) else { return nil }
        return Draft(url: url, bodyToCopy: body)
    }

    private func newIssueURL(includeBody: Bool) -> URL? {
        let url = Self.issuesURL.appendingPathComponent("new")
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var items = [URLQueryItem(name: "title", value: title)]
        if includeBody { items.append(URLQueryItem(name: "body", value: body)) }
        components?.queryItems = items
        // GitHub decodes a literal plus sign in a query as a space.
        let query = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        components?.percentEncodedQuery = query
        guard let result = components?.url, result.absoluteString.utf8.count <= 1800 else { return nil }
        return result
    }
}
