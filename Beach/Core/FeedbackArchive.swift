import Foundation

enum FeedbackArchive {
    static let mediaCountLimit = 5
    static let mediaByteLimit = 24_000_000
    static let mediaDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("BeachFeedbackMedia", isDirectory: true).standardizedFileURL

    static func make(report: String, media: [URL]) async throws -> URL {
        try await prepare(report: report, media: media).url
    }

    struct Package {
        let url: URL
        // Never reopen the shared Documents path for an upload. It can be
        // replaced by another export or an edit in Files during confirmation.
        let bytes: Data
    }

    static func prepare(report: String, media: [URL]) async throws -> Package {
        do {
            let documents = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                        appropriateFor: nil, create: true)
            return try package(report: report, media: media, source: mediaDirectory,
                               destination: documents.appendingPathComponent("Feedback", isDirectory: true))
        } catch let error as BeachError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw BeachError("反馈包保存失败，请检查可用空间和所选附件后重试。")
        }
    }

    static func export(report: String, media: [URL], source: URL, destination: URL,
                       diagnosticLog: Data? = nil, compress: (URL) throws -> Data = zip) throws -> URL {
        try package(report: report, media: media, source: source, destination: destination, diagnosticLog: diagnosticLog, compress: compress).url
    }

    static func package(report: String, media: [URL], source: URL, destination: URL,
                        diagnosticLog: Data? = nil, compress: (URL) throws -> Data = zip) throws -> Package {
        try Task.checkCancellation()
        guard media.count <= mediaCountLimit else { throw BeachError("最多可添加 5 个附件。") }
        guard report.utf8.count <= 25_000_000 else { throw BeachError("反馈内容过长，请精简后重试。") }

        let files = FileManager.default
        let temp = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let package = temp.appendingPathComponent("Beach", isDirectory: true)
        defer { try? files.removeItem(at: temp) }
        try files.createDirectory(at: package, withIntermediateDirectories: true)
        try report.write(to: package.appendingPathComponent("Feedback.txt"), atomically: true, encoding: .utf8)
        let rawLog = diagnosticLog ?? DiagnosticLog.shared.exportData()
        if !rawLog.isEmpty, let decoded = String(data: rawLog, encoding: .utf8) {
            let safe = DiagnosticLog.sanitize(decoded)
            if !safe.isEmpty {
                try Data(safe.utf8).write(to: package.appendingPathComponent("diagnostics.log"), options: .atomic)
            }
        }

        var remaining = mediaByteLimit
        for (index, item) in media.enumerated() {
            try Task.checkCancellation()
            let ext = item.pathExtension.lowercased()
            guard item.isFileURL, item.deletingLastPathComponent().standardizedFileURL == source.standardizedFileURL,
                  !ext.isEmpty, ext.count <= 12, ext.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) }) else {
                throw BeachError("附件无效，请重新选择图片或视频。")
            }
            let info = try item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size > 0 else {
                throw BeachError("无法读取附件，请重新选择。")
            }
            guard size <= remaining else { throw BeachError("附件合计不能超过 24 MB。") }
            let bytes = try Data(contentsOf: item, options: .mappedIfSafe)
            guard bytes.count == size else { throw BeachError("附件已变更，请重新选择。") }
            remaining -= size
            try bytes.write(to: package.appendingPathComponent("Attachment-\(index + 1).\(ext)"))
        }

        try Task.checkCancellation()
        let data = try compress(package)
        guard !data.isEmpty, data.count <= 25_000_000 else { throw BeachError("请减少附件或缩短描述，反馈包不能超过 25 MB。") }
        try Task.checkCancellation()
        try files.createDirectory(at: destination, withIntermediateDirectories: true)
        let output = destination.appendingPathComponent(media.isEmpty ? "Beach-Basic.zip" : "Beach-Full.zip")
        #if os(iOS)
        try data.write(to: output, options: [.atomic, .completeFileProtection])
        #else
        try data.write(to: output, options: .atomic)
        #endif
        return Package(url: output, bytes: data)
    }

    private static func zip(_ directory: URL) throws -> Data {
        #if canImport(Darwin)
        var coordinationError: NSError?
        var result: Result<Data, Error>?
        // The upload representation of a directory is a local ZIP, valid only inside the accessor.
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: directory, options: .forUploading, error: &coordinationError) { url in
            result = Result { try Data(contentsOf: url, options: .mappedIfSafe) }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw BeachError("无法生成反馈包，请重试。") }
        return try result.get()
        #else
        throw BeachError("请在 Apple 设备上导出反馈包。")
        #endif
    }
}
