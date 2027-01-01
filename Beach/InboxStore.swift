import Foundation
import Observation
import Security

private enum InboxStore {
    static let addressKey = "beach.inbox.url"
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: Bundle.main.bundleIdentifier ?? "Beach",
        kSecAttrAccount as String: "beach-inbox-v1"
    ]

    private struct Credential: Codable {
        let address: String
        let token: String
    }

    static func read(address: String) throws -> InboxConfig? {
        guard !address.isEmpty else { return nil }
        var attributes = query
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw BeachError("无法读取临时导入口令，请解锁 iPhone 再试。")
        }
        // A replaced or restored defaults file must never redirect a saved credential.
        let credential = try JSONDecoder().decode(Credential.self, from: data)
        guard address == credential.address else { return nil }
        return try InboxConfig(address: address, token: credential.token)
    }

    static func save(_ config: InboxConfig?) throws {
        guard let config else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw BeachError("无法删除临时导入口令。")
            }
            UserDefaults.standard.removeObject(forKey: addressKey)
            return
        }
        let credential = Credential(address: config.address, token: config.token)
        let values: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(credential),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw BeachError("无法将临时导入口令存入钥匙串。") }
        UserDefaults.standard.set(config.address, forKey: addressKey)
    }
}

@Observable @MainActor
final class InboxCoordinator {
    private(set) var address = UserDefaults.standard.string(forKey: InboxStore.addressKey) ?? ""
    private(set) var client: InboxClient?
    private(set) var loadError: String?
    var showingInbox = false
    var pendingImportText: String?
    var pendingPlayTaskID: String?
    private(set) var importID = UUID()
    private(set) var playing: InboxPlaybackRequest?
    private(set) var playerID = UUID()
    private var playbackRequest: UUID?
    private var autoplay = InboxAutoplay()

    init() { reloadIfNeeded() }

    func reloadIfNeeded() {
        guard client == nil else { return }
        do {
            if let config = try InboxStore.read(address: address) {
                client = InboxClient(config: config)
            }
            loadError = nil
        } catch { loadError = readableError(error) }
    }

    func configuration(address: String, token: String) throws -> InboxConfig {
        if token.isEmpty, let stored = try InboxStore.read(address: InboxConfig.normalizedAddress(address)) {
            return stored
        }
        return try InboxConfig(address: address, token: token)
    }

    func save(_ config: InboxConfig?) throws {
        try InboxStore.save(config)
        loadError = nil
        if let config, client?.uses(config) == true { return }
        if client != nil { pendingPlayTaskID = nil }
        autoplay = InboxAutoplay()
        closePlayback()
        address = config?.address ?? ""
        client = config.map { InboxClient(config: $0) }
    }

    func open(_ url: URL) {
        guard let action = InboxImportLink.parseIncomingAction(url) else { return }
        playbackRequest = nil
        switch action {
        case .importText(let text):
            pendingPlayTaskID = nil
            pendingImportText = text
        case .playTask(let id):
            pendingImportText = nil
            pendingPlayTaskID = id
        }
        importID = UUID()
        showingInbox = true
    }

    func closePlayback() {
        playbackRequest = nil
        playing = nil
    }

    func play(_ request: InboxPlaybackRequest, session: BeachSession?, shouldContinue: () -> Bool = { true }) async {
        guard let session, !session.erased, !Task.isCancelled, client === request.item.client,
              shouldContinue() else { return }
        let previous = session.playerID
        playbackRequest = request.id
        defer { if playbackRequest == request.id { playbackRequest = nil } }
        playing = nil
        session.playerMode = .fullScreen
        let ready = await session.stopActivePlayback()
        guard playbackRequest == request.id, client === request.item.client, !request.item.deleted,
              !Task.isCancelled, !session.erased, session.playing == nil, session.playerID == previous,
              shouldContinue() else { return }
        guard ready else { session.notice = BeachSession.handoffFailure; return }
        playerID = request.id
        session.closeInboxPlayer = { [weak self, id = request.id] in
            if self?.playing?.id == id { self?.playing = nil }
        }
        playing = request
    }

    func resolveEmbyFilm(for task: InboxTask, client: InboxClient, session: BeachSession?) async throws
        -> (task: InboxTask, film: Film?) {
        guard self.client === client, session?.erased != true else { throw CancellationError() }
        let current = try await client.refreshingEmbyID(for: task)
        guard self.client === client, session?.erased != true else { throw CancellationError() }
        let film = try await session?.inboxFilm(for: current)
        guard self.client === client, session?.erased != true, !Task.isCancelled else { throw CancellationError() }
        return (current, film)
    }

    func playInEmby(_ task: InboxTask, client: InboxClient, session: BeachSession?, automatic: Bool = false,
                    shouldContinue: () -> Bool = { true }, dismissInbox: () -> Void) async throws {
        guard self.client === client, !Task.isCancelled, shouldContinue() else { throw CancellationError() }
        try await autoplay.perform(taskID: automatic ? task.id : nil) {
            try await handoffToEmby(task, client: client, session: session,
                                    shouldContinue: shouldContinue, dismissInbox: dismissInbox)
        }
    }

    private func handoffToEmby(_ task: InboxTask, client: InboxClient, session: BeachSession?,
                               shouldContinue: () -> Bool, dismissInbox: () -> Void) async throws {
        let request = UUID()
        playbackRequest = request
        defer { if playbackRequest == request { playbackRequest = nil } }
        let previous = session?.playerID
        let (current, match) = try await resolveEmbyFilm(for: task, client: client, session: session)
        guard playbackRequest == request, session?.playerID == previous, self.client === client,
              !Task.isCancelled, shouldContinue() else {
            throw CancellationError()
        }
        guard let session, !session.erased, let match else {
            guard session?.client.emby != nil else { throw BeachError("请先连接 Emby 媒体库。") }
            let code = current.lookupCode.isEmpty ? current.title : current.lookupCode
            throw BeachError("当前 Emby 库未找到对应影片（\(code)），请在扫描完成后重试。")
        }
        playing = nil
        let ready = await session.stopActivePlayback()
        guard playbackRequest == request, self.client === client, !session.erased, !Task.isCancelled,
              session.playerID == previous, session.playing == nil, shouldContinue() else {
            throw CancellationError()
        }
        guard ready else { throw BeachError(BeachSession.handoffFailure) }
        dismissInbox()
        session.playing = match
    }
}
