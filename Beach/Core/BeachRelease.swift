import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct BeachVersion: Comparable {
    let number: String
    let beta: Int?

    static let current: BeachVersion = {
        let info = Bundle.main.infoDictionary
        let release = info?["BeachReleaseVersion"] as? String
        let marketing = info?["CFBundleShortVersionString"] as? String
        return release.flatMap(BeachVersion.init) ?? marketing.flatMap(BeachVersion.init) ?? BeachVersion("0.0.0")!
    }()
    static let currentBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"

    init?(_ value: String) {
        let parts = value.components(separatedBy: "-beta.")
        let numbers = parts[0].components(separatedBy: ".")
        guard parts.count <= 2, numbers.count == 3 else { return nil }
        for component in numbers {
            guard let n = UInt(component), String(n) == component else { return nil }
        }
        number = parts[0]
        if parts.count == 2 {
            guard let index = Int(parts[1]), index > 0, String(index) == parts[1] else { return nil }
            beta = index
        } else {
            beta = nil
        }
    }

    var displayName: String { beta.map { "\(number) Beta \($0)" } ?? number }

    static func < (lhs: Self, rhs: Self) -> Bool {
        if lhs.number != rhs.number {
            return lhs.number.compare(rhs.number, options: .numeric) == .orderedAscending
        }
        guard let left = lhs.beta else { return false }
        guard let right = rhs.beta else { return true }
        return left < right
    }
}

struct BeachRelease: Identifiable {
    static let page = URL(string: "https://github.com/genanalucy/beach-releases/releases")!
    private static let assetName = "Beach-unsigned.ipa"

    let id: String
    let version: BeachVersion
    let title: String
    let notes: String
    let downloadURL: URL
    let size: Int64

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let state: String
            let size: Int64
        }

        let tagName: String
        let draft: Bool
        let name: String?
        let body: String?
        let assets: [Asset]
    }

    static func decode(_ data: Data, status: Int) throws -> [Self] {
        switch status {
        case 200: break
        case 403, 429: throw BeachError("GitHub 暂时限制了请求，请稍后重试或打开下载页。", status: status)
        default: throw BeachError("暂时无法读取 GitHub 上的版本信息。", status: status)
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let releases = try decoder.decode([Release].self, from: data)
        return releases.compactMap { item -> Self? in
            let tag = item.tagName
            guard !item.draft, tag.hasPrefix("v"), let version = BeachVersion(String(tag.dropFirst())),
                  let asset = item.assets.first(where: { $0.name == assetName && $0.state == "uploaded" && $0.size > 0 })
            else { return nil }
            // Only link to the fixed public repository and the validated version tag.
            let url = page.appendingPathComponent("download").appendingPathComponent(tag).appendingPathComponent(assetName)
            return Self(id: tag, version: version, title: item.name ?? version.displayName,
                        notes: (item.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                        downloadURL: url, size: asset.size)
        }.sorted { $0.version > $1.version }
    }

    static func fetch() async throws -> [Self] {
        // GitHub's /latest endpoint excludes the Beta channel.
        let url = URL(string: "https://api.github.com/repos/genanalucy/beach-releases/releases?per_page=30")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Beach-iOS", forHTTPHeaderField: "User-Agent")
        request.httpShouldHandleCookies = false
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        return try decode(data, status: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }
}
