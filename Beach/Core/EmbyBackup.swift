import Foundation

struct LegacyPreview {
    let films: Int
    let playlists: Int
    let unmatched: Int
    let names: [String]
    fileprivate let namespace: String
    fileprivate let selection: [String]
    fileprivate let payload: EmbyPersonal
}

struct LegacyRecords: Decodable {
    struct Entry: Decodable {
        var id: Int
        var code: String?
        var pathHash: String
        var likeReason: String
        var later: Bool
        var rating: Int
        var feedback: String
        var playSeconds: Double

        var relevant: Bool {
            !likeReason.isEmpty || later || rating > 0 || feedback == "dislike" || playSeconds > 0
        }
    }
    var items: [Entry]
    var playlists: [BeachPlaylist]
    var following: [BeachFollow]
}

struct BeachArchive: Codable {
    let version: Int
    let created: Date
    let namespace: String
    let personal: EmbyPersonal
}

enum PersonalRestore {
    case archive(BeachArchive)
    case legacy(LegacyPreview)
}

extension EmbyPersonal {
    // A changed server field wins conflicts. Independent changes can be combined.
    static func merging(base: Self, device: Self, server: Self) -> Self {
        var output = server
        for id in Set(base.films.keys).union(device.films.keys) {
            let prior = base.films[id] ?? EmbyPreference()
            let current = device.films[id] ?? EmbyPreference()
            guard prior != current else { continue }
            var remote = server.films[id] ?? EmbyPreference()
            func merge<T: Equatable>(_ key: WritableKeyPath<EmbyPreference, T>) {
                if remote[keyPath: key] == prior[keyPath: key] { remote[keyPath: key] = current[keyPath: key] }
            }
            merge(\.rating)
            merge(\.later)
            merge(\.reason)
            merge(\.disliked)
            merge(\.hidden)
            merge(\.watched)
            merge(\.last)
            merge(\.title)
            merge(\.tags)
            merge(\.code)
            output.films[id] = remote
        }

        // Merge each manual playlist or smart rule as one unit.
        func mergeLists<List: Identifiable & Equatable>(_ prior: [List], _ current: [List], _ saved: [List]) -> [List] {
            let original = Dictionary(prior.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let edited = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let remote = Dictionary(saved.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var merged = remote
            for id in Set(original.keys).union(edited.keys) where original[id] == remote[id] {
                merged[id] = edited[id]
            }
            return (saved + current).compactMap { merged.removeValue(forKey: $0.id) }
        }
        output.lists = mergeLists(base.lists, device.lists, server.lists)
        let smart = mergeLists(base.smartLists ?? [], device.smartLists ?? [], server.smartLists ?? [])
        output.smartLists = smart.isEmpty ? nil : smart
        let before = Set(base.follows), now = Set(device.follows)
        var seen = Set<BeachFollow>()
        output.follows = (server.follows + device.follows.filter { !before.contains($0) }).filter {
            (!before.contains($0) || now.contains($0)) && seen.insert($0).inserted
        }
        output.imported = server.imported || device.imported
        return output
    }
}

extension EmbyStore {
    private func legacyPaths() -> [String: Set<Int>] {
        var byPath: [String: Set<Int>] = [:]
        for (key, rows) in groups {
            for row in rows {
                let candidates = [row.movie.path] + row.movie.sources.map(\.path)
                for case let path? in candidates where path.hasPrefix("/mnt/") && !path.contains("://") {
                    byPath[path, default: []].insert(key)
                }
            }
        }
        return byPath
    }

    func exportPersonal() throws -> Data {
        guard !erased else { throw CancellationError() }
        return try JSONEncoder().encode(BeachArchive(version: 1, created: Date(), namespace: namespace, personal: local.personal))
    }

    func inspectPersonal(_ data: Data) throws -> PersonalRestore {
        guard !data.isEmpty, data.count <= 64 * 1024 * 1024 else { throw BeachError("备份文件为空或过大。") }
        let decoder = JSONDecoder()
        if let archive = try? decoder.decode(BeachArchive.self, from: data) {
            guard archive.version == 1 else { throw BeachError("暂不支持此备份版本。") }
            guard archive.namespace == namespace else { throw BeachError("这份备份属于其他 Emby 账号。") }
            return .archive(archive)
        }
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let records = try? decoder.decode(LegacyRecords.self, from: data) else {
            throw BeachError("无法识别此备份，请选择 Beach 导出的 JSON 文件。")
        }
        guard !local.personal.imported else { throw BeachError("此账号已导入过旧库记录。") }
        guard !groups.isEmpty else { throw BeachError("请先载入所选 Emby 媒体库。") }
        return .legacy(preview(records, paths: legacyPaths()))
    }

    func restorePersonal(_ incoming: PersonalRestore) async throws {
        switch incoming {
        case .legacy(let preview): try await importLegacy(preview)
        case .archive(let archive):
            guard archive.namespace == namespace, archive.version == 1, !erased else {
                throw BeachError("账号或备份版本不匹配。")
            }
            var merged = local
            merged.personal = EmbyPersonal.merging(base: EmbyPersonal(), device: archive.personal,
                                                   server: local.personal)
            try save(merged, "account.json")
            local = merged
            for id in archive.personal.films.keys where groups[id] != nil { project(id) }
            indexRevision += 1
        }
    }

    func preview(_ records: LegacyRecords, paths: [String: Set<Int>]) -> LegacyPreview {
        var hashes: [String: Int] = [:]
        for (path, ids) in paths where ids.count == 1 { hashes[beachDigest(path)] = ids.first }
        var byCode: [String: Set<String>] = [:]
        for entries in groups.values {
            for entry in entries {
                if let code = Self.code(entry.movie) { byCode[code, default: []].insert(entry.movie.id) }
            }
        }
        let counts = Dictionary(grouping: records.items.compactMap { $0.code?.uppercased() }, by: { $0 })
        let needed = Set(records.playlists.flatMap(\.assetIDs)).union(records.items.filter(\.relevant).map(\.id))
        var mapping: [Int: Int] = [:]
        var incoming = EmbyPersonal()
        for row in records.items where needed.contains(row.id) {
            var match = hashes[row.pathHash]
            if match == nil, let code = row.code?.uppercased(), counts[code]?.count == 1,
               let candidates = byCode[code], candidates.count == 1 {
                match = candidates.first.flatMap { itemGroups[$0] }
            }
            guard let id = match else { continue }
            mapping[row.id] = id
            if row.relevant {
                var value = incoming.films[id] ?? EmbyPreference()
                if value.reason.isEmpty { value.reason = row.likeReason }
                value.later = value.later || row.later
                value.rating = max(value.rating, row.rating)
                value.disliked = value.disliked || row.feedback == "dislike"
                value.watched = max(value.watched, row.playSeconds)
                incoming.films[id] = value
            }
        }
        for list in records.playlists {
            var seen = Set<Int>()
            let ids = list.assetIDs.compactMap { mapping[$0] }.filter { seen.insert($0).inserted }
            guard !ids.isEmpty || list.assetIDs.isEmpty else { continue }
            let id = beachID("legacy:\(namespace):\(list.id)")
            incoming.lists.append(BeachPlaylist(id: id, name: list.name, assetIDs: ids, version: 1))
        }
        incoming.follows = records.following
        incoming.imported = true
        let matched = Set(mapping.values)
        let examples = ordered.filter { matched.contains($0) }.prefix(8).compactMap { cards[$0]?.title }
        return LegacyPreview(films: matched.count, playlists: incoming.lists.count,
                             unmatched: needed.count - mapping.count, names: examples,
                             namespace: namespace, selection: selectedLibraries().map(\.id), payload: incoming)
    }

    func importLegacy(_ preview: LegacyPreview) async throws {
        guard !erased, preview.namespace == namespace, preview.selection == selectedLibraries().map(\.id),
              !local.personal.imported else { throw BeachError("预览已失效或记录已导入。") }
        let ids = Set(preview.payload.films.keys).union(preview.payload.lists.flatMap(\.assetIDs))
        guard ids.allSatisfy({ groups[$0] != nil }) else { throw BeachError("媒体库已更新，请重新预览。") }
        var edited = local
        edited.personal = EmbyPersonal.merging(base: EmbyPersonal(), device: preview.payload, server: local.personal)
        try save(edited, "account.json")
        local = edited
        for id in ids { project(id) }
        indexRevision += 1
    }
}
