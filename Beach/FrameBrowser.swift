import SwiftUI
import UIKit
import Combine

struct FrameBrowser: View {
    @AppStorage(FrameTimeline.enabledKey) private var fullTimeline = FrameTimeline.enabledByDefault
    @Environment(BeachSession.self) private var session: BeachSession?
    @Environment(InboxCoordinator.self) private var inbox: InboxCoordinator?
    @Environment(\.scenePhase) private var phase
    @StateObject private var reader = FrameBrowserReader()
    let film: Film
    let source: BeachSource
    let url: URL
    let direct: Bool
    let timeline: FrameTimeline
    var userAgent: String? = nil
    var allowSaving = true
    var playback: Playback? = nil
    var reload: (() -> Void)? = nil
    let jump: (Double) -> Void
    @State private var follow = true
    @State private var message: String?
    @State private var saved = Set<Int>()
    @State private var current: Int?

    private var canRead: Bool {
        guard fullTimeline, phase == .active, session?.waitingForPlayerTeardown != true else { return false }
        return playback != nil || session?.playerMode != .fullScreen || (session?.playing == nil && inbox?.playing == nil)
    }

    private func acquireSessionPlayer(_ stopPreview: @escaping @MainActor () -> Void) -> (@MainActor () -> Void)? {
        guard let session else { return {} }
        guard !session.erased, !session.waitingForPlayerTeardown else { return nil }
        let token = UUID()
        session.registerActivePlayer(token, stopPreview: stopPreview)
        return { [weak session] in session?.unregisterActivePlayer(token) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(source.displayName).font(.subheadline).lineLimit(1)
                Spacer()
                if !reader.failed.isEmpty {
                    Button("重试", systemImage: "arrow.clockwise") {
                        if let reload { reload() }
                        else if canRead {
                            reader.retry(timeline, url: url, direct: direct, userAgent: userAgent,
                                         acquirePlayer: acquireSessionPlayer)
                        }
                    }
                }
                if playback != nil {
                    Button {
                        follow.toggle()
                    } label: {
                        Image(systemName: follow ? "lock.fill" : "lock.open")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(follow ? "停止跟随播放" : "跟随播放位置")
                    .help(follow ? "停止跟随播放" : "跟随播放位置")
                }
            }
            .padding(.horizontal)
            .frame(minHeight: 44)
            if reader.paused {
                Label("连续取帧失败，已暂停读取", systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal).padding(.bottom, 8)
            }
            FrameGrid(reader: reader, current: current, timeline: timeline, follow: $follow,
                      saved: saved, jump: jump, save: allowSaving && session != nil ? save : nil)
        }
        .navigationTitle("全片画面")
        .navigationBarTitleDisplayMode(.inline)
        .beachBackground(plain: true)
        .onReceive(playback?.$position.eraseToAnyPublisher() ?? Empty<Double, Never>().eraseToAnyPublisher()) {
            let index = timeline.index(at: $0)
            if current != index { current = index }
        }
        .task(id: canRead) {
            if canRead {
                reader.start(timeline, url: url, direct: direct, userAgent: userAgent,
                             acquirePlayer: acquireSessionPlayer)
            } else {
                reader.stop()
            }
        }
        .onDisappear { reader.stop() }
        .alert("精彩时刻", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(message ?? "") }
    }

    private func save(_ index: Int) {
        guard allowSaving, let session, saved.insert(index).inserted else { return }
        let time = reader.times[index] ?? timeline.seconds(at: index)
        let mark = ViewingMark(id: UUID(), date: Date(), filmID: film.id, sourceID: source.id,
                               title: film.title, position: time)
        let jpeg = reader.images[index]?.jpegData(compressionQuality: 0.8)
        Task {
            do {
                try await session.viewing.addMoment(mark, jpeg: jpeg)
                session.momentRevision += 1
                if jpeg == nil { message = "画面暂不可用，已保存时间点。" }
            } catch {
                saved.remove(index)
                message = "无法保存精彩时刻。"
            }
        }
    }
}

private struct FrameGrid: View {
    @ObservedObject var reader: FrameBrowserReader
    let current: Int?
    let timeline: FrameTimeline
    @Binding var follow: Bool
    let saved: Set<Int>
    let jump: (Double) -> Void
    let save: ((Int) -> Void)?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 138, maximum: 240), spacing: 8)], spacing: 8) {
                    ForEach(0..<timeline.count, id: \.self) { index in
                        cell(index)
                            .id(index)
                            .onAppear { reader.show(index) }
                            .onDisappear { reader.hide(index) }
                    }
                }.padding(.horizontal, 12).padding(.bottom, 12)
            }
            .simultaneousGesture(DragGesture(minimumDistance: 12).onChanged { _ in follow = false })
            .onChange(of: follow ? current : nil, initial: true) { _, index in
                if let index { proxy.scrollTo(index, anchor: .center) }
            }
        }
    }

    private func cell(_ index: Int) -> some View {
        let seconds = reader.times[index] ?? timeline.seconds(at: index)
        let timestamp = PlaybackGeometry.timestamp(seconds)
        return Button { jump(seconds) } label: {
            Color.black.aspectRatio(16.0 / 9, contentMode: .fit)
                .overlay {
                    if let image = reader.images[index] {
                        Image(uiImage: image).resizable().scaledToFit()
                    } else if reader.failed.contains(index) {
                        Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
                    } else if reader.active == index {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: "play.fill").foregroundStyle(.white.opacity(0.35))
                    }
                }
                .overlay(alignment: .bottomLeading) {
                    Text(timestamp).font(.caption.monospacedDigit().weight(.medium))
                        .padding(4).background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                }
                .overlay(alignment: .topTrailing) {
                    if saved.contains(index) {
                        Image(systemName: "bookmark.fill").padding(6).shadow(radius: 2)
                    }
                }
                .foregroundStyle(.white)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay {
                    if current == index { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.sea, lineWidth: 3) }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("从 \(timestamp) 播放")
        .contextMenu {
            Button("从这里播放", systemImage: "play.fill") { jump(seconds) }
            if let save {
                Button(saved.contains(index) ? "已收藏" : "收藏精彩时刻", systemImage: "bookmark") { save(index) }
                    .disabled(saved.contains(index))
            }
        }
    }
}
