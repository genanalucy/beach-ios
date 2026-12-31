import AVFoundation
import BeachMPV
import SwiftUI
import UIKit

@MainActor
struct InboxPlayerView: View {
    let item: InboxItem
    let stream: InboxStream
    @Environment(BeachSession.self) private var session: BeachSession?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @AppStorage("beach.play.cacheMS") private var cacheMS = 1000
    @AppStorage("beach.ui.entry") private var entry = "landscape"
    @StateObject private var orientation = PlayerOrientation()
    @State private var player: MPVPlayback?
    @State private var resumeOnReturn = false
    @State private var controls = true
    @State private var seeking: Double?
    @State private var speed: Float = 1
    @State private var attempt = 0
    @State private var opening = true
    @State private var failure: String?
    @State private var previousIdleTimer: Bool?

    private var polling: Bool { phase == .active && item.task.needsRefresh }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player {
                InboxSurface(player: player)
                    .id(ObjectIdentifier(player))
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            Color.clear.contentShape(Rectangle()).ignoresSafeArea()
                .onTapGesture { controls.toggle() }
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                overlay
                    .onChange(of: player?.playing) { _, playing in
                        if let previousIdleTimer {
                            UIApplication.shared.isIdleTimerDisabled = playing == true ? true : previousIdleTimer
                        }
                    }
            }
        }
        .preferredColorScheme(.dark)
        .tint(.white)
        .foregroundStyle(.white)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .interactiveDismissDisabled()
        .playerOrientation(orientation, entry: entry)
        .task(id: attempt) { await start() }
        .task(id: polling) { if polling { await item.poll() } }
        .onChange(of: phase) { _, value in
            if value == .background {
                resumeOnReturn = player?.playing == true
                player?.pause()
                player?.background()
            } else if value == .active {
                player?.foreground()
                if resumeOnReturn { player?.play() }
                resumeOnReturn = false
            }
        }
        .onDisappear {
            stop()
            if let previousIdleTimer {
                if session?.playing == nil {
                    UIApplication.shared.isIdleTimerDisabled = previousIdleTimer
                }
                self.previousIdleTimer = nil
            }
            guard session?.playing == nil else { return }
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    @ViewBuilder
    private var overlay: some View {
        let ended = player?.ended == true
        let failed = failure != nil || player?.failed == true || (!opening && player == nil)
        ZStack {
            if ended || failed {
                VStack(spacing: 12) {
                    Text(ended ? "播放结束" : failure ?? "播放已停止")
                    if item.task.playable && !item.busy {
                        Button(ended ? "重新播放" : "重试", systemImage: "arrow.clockwise") {
                            stop()
                            attempt += 1
                        }.buttonStyle(.bordered)
                    }
                }
            } else if opening || player?.ready != true || player?.state.pausedForCache == true {
                ProgressView().controlSize(.large)
            }
            if controls || failed || ended || item.failure != nil || item.task.promotionFailed {
                VStack(spacing: 0) {
                    HStack(spacing: 12) {
                        Button("退出播放", systemImage: "xmark") { dismiss() }
                            .labelStyle(.iconOnly).frame(width: 44, height: 44)
                            .disabled(item.busy)
                        Text(item.task.title).font(.headline).lineLimit(1)
                        Spacer(minLength: 0)
                        InboxTaskActions(item: item, beforeDelete: stop, onDeleted: { dismiss() })
                            .fixedSize(horizontal: true, vertical: false)
                            .disabled(opening)
                    }
                    .padding(.trailing).padding(.vertical, 6)
                    .background(.black.opacity(0.58))
                    if let message = item.failure {
                        Text(message).font(.callout).padding(8).background(.black.opacity(0.7))
                    }
                    if item.task.promotionFailed {
                        Text(item.task.errorMessage).font(.callout).padding(8).background(.black.opacity(0.7))
                    }
                    Spacer()
                    if let player, player.ready { timeline(player) }
                }
            }
        }
    }

    private func timeline(_ player: MPVPlayback) -> some View {
        let duration = player.duration.isFinite ? max(0, player.duration) : 0
        let position = min(duration, max(0, seeking ?? player.position))
        return VStack(spacing: 2) {
            Slider(value: Binding(
                get: { position },
                set: { seeking = $0 }
            ), in: 0...max(1, duration), onEditingChanged: { editing in
                if !editing, let seeking {
                    player.seek(seeking)
                    self.seeking = nil
                }
            })
            .disabled(!player.seekable || duration <= 0)
            .accessibilityLabel("播放进度")
            HStack(spacing: 14) {
                Button {
                    if player.playing { player.pause() } else { player.play() }
                } label: {
                    Image(systemName: player.playing ? "pause.fill" : "play.fill")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(player.playing ? "暂停" : "播放")
                Text("\(PlaybackGeometry.timestamp(position)) / \(PlaybackGeometry.timestamp(duration))")
                    .font(.subheadline.monospacedDigit())
                Spacer()
                Menu {
                    ForEach([Float(0.5), 1, 1.25, 1.5, 1.75, 2], id: \.self) { rate in
                        Button {
                            speed = rate
                            player.rate = rate
                        } label: {
                            Text("\(rate.formatted())×")
                            if speed == rate { Image(systemName: "checkmark") }
                        }
                    }
                } label: {
                    Text("\(speed.formatted())×").font(.headline).frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel("播放速度 \(speed.formatted()) 倍")
            }
        }
        .padding(.horizontal).padding(.vertical, 6)
        .background(.black.opacity(0.58))
    }

    private func start() async {
        opening = true
        failure = nil
        defer { opening = false }
        do {
            let source: InboxStream
            if attempt == 0 { source = stream }
            else { source = try await item.client.stream(id: item.task.id) }
            try source.validate()
            if let session {
                await session.stopActivePlayback()
            }
            guard !Task.isCancelled, !item.deleted else { return }
            if previousIdleTimer == nil {
                previousIdleTimer = UIApplication.shared.isIdleTimerDisabled
            }
            let audio = AVAudioSession.sharedInstance()
            try? audio.setCategory(.playback, mode: .moviePlayback)
            try? audio.setPreferredIOBufferDuration(0.015)
            try? audio.setActive(true)
            let engine = MPVPlayback(url: source.url, direct: true, cacheMS: cacheMS,
                                     muted: false, userAgent: source.userAgent)
            engine.rate = speed
            player = engine
            if phase == .background { engine.background() }
            else { engine.start() }
        } catch {
            if !Task.isCancelled { failure = readableError(error) }
        }
    }

    private func stop() {
        player?.stop()
        player = nil
        seeking = nil
        resumeOnReturn = false
    }
}

private struct InboxSurface: UIViewRepresentable {
    let player: MPVPlayback

    func makeUIView(context: Context) -> UIView { player.view }

    func updateUIView(_ view: UIView, context: Context) {
        (view as? MPVSurface)?.updateDrawable()
    }
}
