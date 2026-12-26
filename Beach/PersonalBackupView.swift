import SwiftUI
import UniformTypeIdentifiers

private struct PersonalDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }

    static func read(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try file.read(upToCount: 64 * 1024 * 1024 + 1) ?? Data()
    }
}

struct PersonalBackupView: View {
    @Environment(BeachSession.self) private var session
    let store: EmbyStore
    @State private var document: PersonalDocument?
    @State private var exporting = false
    @State private var importing = false
    @State private var preview: PersonalRestore?
    @State private var restore = false
    @State private var working = false
    @State private var status: String?

    var body: some View {
        Form {
            Section("当前账号") {
                LabeledContent("服务器", value: store.account.address)
                LabeledContent("账号", value: store.account.username)
            }
            Section {
                Button("导出个人数据", systemImage: "square.and.arrow.up") {
                    run {
                        document = PersonalDocument(data: try await store.exportPersonal())
                        exporting = true
                    }
                }
                Button("选择备份文件", systemImage: "folder") { importing = true }
            }
            if let preview {
                Section("导入预览") {
                    switch preview {
                    case .archive(let archive):
                        LabeledContent("备份时间", value: archive.created.formatted())
                        LabeledContent("影片偏好", value: "\(archive.personal.films.count)")
                        LabeledContent("片单", value: "\(archive.personal.lists.count)")
                        LabeledContent("智能片单", value: "\(archive.personal.smartLists?.count ?? 0)")
                        LabeledContent("关注", value: "\(archive.personal.follows.count)")
                    case .legacy(let legacy):
                        LabeledContent("匹配影片", value: "\(legacy.films)")
                        LabeledContent("片单", value: "\(legacy.playlists)")
                        LabeledContent("未匹配", value: "\(legacy.unmatched)")
                    }
                    Button("合并到此账号", systemImage: "square.and.arrow.down") { restore = true }
                    Button("取消", role: .cancel) { self.preview = nil }
                }
            }
            if working { ProgressView() }
            if let status { Text(status).font(.footnote).foregroundStyle(.secondary) }
        }
        .disabled(working)
        .beachBackground(grouped: true)
        .navigationTitle("数据备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(isPresented: $exporting, document: document, contentType: .json,
                      defaultFilename: "Beach-\(Int(Date().timeIntervalSince1970))") { result in
            document = nil
            switch result {
            case .success: status = "已导出个人数据"
            case .failure(let error): status = error.localizedDescription
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            preview = nil
            run {
                let url = try result.get()
                let data = try await Task.detached { try PersonalDocument.read(url) }.value
                preview = try await store.inspectPersonal(data)
            }
        }
        .alert("合并备份？", isPresented: $restore) {
            Button("合并") {
                guard let preview else { return }
                run {
                    try await store.restorePersonal(preview)
                    self.preview = nil
                    await session.reindex()
                    status = "已合并个人数据"
                }
            }
            Button("取消", role: .cancel) {}
        } message: { Text("冲突时保留本机已有的偏好和片单。Emby 观看记录保持不变。") }
    }

    private func run(_ block: @escaping @MainActor () async throws -> Void) {
        guard !working else { return }
        working = true
        status = nil
        Task { @MainActor in
            defer { working = false }
            do { try await block() }
            catch { status = (error as? BeachError)?.message ?? error.localizedDescription }
        }
    }
}
