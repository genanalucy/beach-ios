import AVFoundation
import CoreTransferable
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct FeedbackMediaPicker: View {
    @Binding var files: [URL]
    @Binding var loading: Bool
    @State private var selection: [PhotosPickerItem] = []
    @State private var importing: Task<Void, Never>?
    @State private var completed = 0
    @State private var failure: String?

    var body: some View {
        FeedbackGroup("图片或视频（选填，最多 \(FeedbackArchive.mediaCountLimit) 个）") {
            VStack(spacing: 12) {
                if !files.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 76), spacing: 8)], spacing: 8) {
                        ForEach(files, id: \.self) { file in
                            FeedbackThumbnail(file: file) {
                                files.removeAll { $0 == file }
                                Self.discard([file])
                                failure = nil
                            }
                        }
                    }
                    .disabled(loading)
                }
                if loading {
                    HStack {
                        ProgressView()
                        Text("正在导入 \(min(completed + 1, selection.count))/\(selection.count)")
                        Spacer()
                        Button("取消", action: cancel)
                    }
                } else if files.count < FeedbackArchive.mediaCountLimit {
                    PhotosPicker(selection: $selection, maxSelectionCount: FeedbackArchive.mediaCountLimit - files.count,
                                 selectionBehavior: .ordered, matching: .any(of: [.images, .videos]),
                                 preferredItemEncoding: .current) {
                        Label("添加图片或视频", systemImage: "photo.on.rectangle")
                            .frame(maxWidth: .infinity, minHeight: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if let failure {
                    Text(failure).font(.footnote).foregroundStyle(.orange)
                }
            }
        }
        .onChange(of: selection) { _, items in
            guard !items.isEmpty, !loading else { return }
            loading = true
            completed = 0
            failure = nil
            importing = Task { await add(items) }
        }
        .onDisappear(perform: cancel)
    }

    @MainActor
    private func add(_ items: [PhotosPickerItem]) async {
        var batch: [URL] = []
        defer {
            Self.discard(batch)
            if !Task.isCancelled {
                selection = []
                importing = nil
                loading = false
            }
        }
        do {
            var remaining = FeedbackArchive.mediaByteLimit
            for file in files { remaining -= try FeedbackImport.size(of: file) }
            for item in items {
                try Task.checkCancellation()
                guard let media = try await item.loadTransferable(type: FeedbackImport.self) else {
                    throw CocoaError(.fileReadUnknown)
                }
                try Task.checkCancellation()
                remaining -= media.bytes
                guard remaining >= 0 else { throw FeedbackImport.TooLarge() }
                batch.append(try media.takeFile())
                completed += 1
            }
            guard files.count + batch.count <= FeedbackArchive.mediaCountLimit else { return }
            files.append(contentsOf: batch)
            batch.removeAll()
        } catch {
            guard !Task.isCancelled else { return }
            failure = error is FeedbackImport.TooLarge
                ? "图片和视频合计不能超过 24 MB，本次选择未添加。"
                : "无法导入本次选择的附件，请确认文件可用后重试。"
        }
    }

    private func cancel() {
        guard let importing else { return }
        importing.cancel()
        self.importing = nil
        selection = []
        loading = false
    }

    nonisolated static func discard(_ files: [URL]) {
        for file in files where file.deletingLastPathComponent().standardizedFileURL == FeedbackArchive.mediaDirectory {
            try? FileManager.default.removeItem(at: file)
        }
    }
}

// The provider's URL expires when its import closure returns. Keep the copy owned by
// the transfer until the picker accepts it, even if an iCloud download finishes late.
private final class FeedbackImport: Transferable {
    struct TooLarge: Error {}
    let bytes: Int
    private let staged: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try FeedbackImport(received.file, kind: .movie)
        }
        FileRepresentation(importedContentType: .image) { received in
            try FeedbackImport(received.file, kind: .image)
        }
    }

    static func size(of file: URL) throws -> Int {
        let attributes = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard attributes.isRegularFile == true, let count = attributes.fileSize, count > 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return count
    }

    private init(_ source: URL, kind: UTType) throws {
        try Task.checkCancellation()
        bytes = try Self.size(of: source)
        guard bytes <= FeedbackArchive.mediaByteLimit else { throw TooLarge() }
        guard let type = UTType(filenameExtension: source.pathExtension), type.conforms(to: kind),
              let ext = type.preferredFilenameExtension else { throw CocoaError(.fileReadUnknown) }
        let directory = FeedbackArchive.mediaDirectory
        staged = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(ext)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try FileManager.default.copyItem(at: source, to: staged)
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
    }

    func takeFile() throws -> URL {
        let file = FeedbackArchive.mediaDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(staged.pathExtension)
        try FileManager.default.moveItem(at: staged, to: file)
        return file
    }

    deinit { try? FileManager.default.removeItem(at: staged) }
}

private struct FeedbackThumbnail: View {
    let file: URL
    let remove: () -> Void
    @State private var thumbnail: CGImage?

    private var video: Bool { UTType(filenameExtension: file.pathExtension)?.conforms(to: .movie) == true }

    var body: some View {
        Color.secondary.opacity(0.12)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1).resizable().scaledToFill()
                } else {
                    Image(systemName: video ? "video" : "photo")
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(alignment: .bottomLeading) {
                if video {
                    Image(systemName: "play.fill").font(.caption).foregroundStyle(.white)
                        .padding(6).background(.black.opacity(0.55), in: Circle()).padding(4)
                }
            }
            .overlay(alignment: .topTrailing) {
                Button(action: remove) {
                    Image(systemName: "xmark.circle.fill").font(.title2)
                        .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.6))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(video ? "移除视频" : "移除图片")
            }
            .task(id: file) {
                let image = await Self.preview(file, video: video)
                if !Task.isCancelled { thumbnail = image }
            }
    }

    nonisolated private static func preview(_ file: URL, video: Bool) async -> CGImage? {
        if video {
            let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 320, height: 320)
            return try? await generator.image(at: .zero).image
        }
        guard let source = CGImageSourceCreateWithURL(file as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 320
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
