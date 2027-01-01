import AVFoundation
import BeachMPV
import MobileVLCKit
import SwiftUI

struct PlayerView: View {
    let film: Film
    let title: String
    let url: URL
    let isDirect: Bool
    let mode: EmbyPlaybackMode
    let embyRoute: EmbyRoute?
    let canFallback: Bool
    let onFallback: (Double) -> Void
    let startAt: Double
    let onProgress: (Double, Double, Bool, Double, Int, [Date: Double]) -> Void
    let onClose: () -> Void
    let onRetry: () -> Void
    let allowSegments: Bool
    let onBypass: () -> Void
    let routeAction: String?
    let onSwitchRoute: () -> Void
    @ObservedObject var orientation: PlayerOrientation
    let onSelect: (Film, EmbyStream?, EmbyPlaybackMode, Bool) -> Void
    let onStop: (Double) -> Void
    var customUserAgent: String? = nil
    var inboxItem: InboxItem? = nil
    var pendingStart: Double? = nil
    var allowFloating = true
    @Environment(BeachSession.self) private var session: BeachSession?

    @StateObject private var playback = Playback()
    @StateObject private var frames = ScrubFrames()
    @StateObject private var levels = PlayerLevels()
    @StateObject private var remote = PlayerRemote()
    var gestures = GesturePreferences()
    @AppStorage("beach.play.forward") private var forward = 10
    @AppStorage("beach.play.backward") private var backward = 10
    @AppStorage("beach.play.backgroundAudio") private var backgroundAudio = false
    @AppStorage("beach.play.resumeForeground") private var resumeForeground = true
    @AppStorage("beach.play.idleAfterPause") private var idleAfterPause = true
    @AppStorage("beach.play.cacheMS") private var cacheMS = 1000
    @AppStorage("beach.osd.network") private var showNetwork = true
    @AppStorage("beach.osd.landscapeOnly") private var osdLandscapeOnly = false
    @AppStorage("beach.osd.startup") private var showStartup = true
    @AppStorage("beach.ui.hide") private var hideDelay = 3
    @AppStorage("beach.ui.brightness") private var independentBrightness = true
    @AppStorage("beach.ui.jumpHint") private var jumpHint = true
    @AppStorage("beach.ui.title") private var showTitle = true
    @AppStorage("beach.ui.preview") private var previewEnabled = true
    @AppStorage(FrameTimeline.enabledKey) private var fullTimeline = FrameTimeline.enabledByDefault
    @AppStorage(FrameTimeline.intervalKey) private var frameInterval = FrameTimeline.defaultInterval
    @AppStorage("beach.button.skip") private var showSkip = true
    @AppStorage("beach.button.play") private var showPlay = true
    @AppStorage("beach.button.scale") private var showScale = true
    @AppStorage("beach.button.rotate") private var showRotate = true
    @AppStorage("beach.button.speed") private var showSpeed = true
    @AppStorage("beach.button.tracks") private var showSubtitles = true
    @AppStorage("beach.button.lock") private var showLock = true
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @AppStorage("fill.landscape") private var landscapeFill = false
    @AppStorage("fill.portrait") private var portraitFill = false
    @AppStorage("beach.zoom.landscape") private var savedLandscapeZoom = 0.0
    @AppStorage("beach.zoom.portrait") private var savedPortraitZoom = 0.0
    @AppStorage("player.rate") private var rate = 1.0
    @State private var visible = true
    @State private var locked = false
    @State private var controlTimer = PlayerControlTimer()
    @State private var scrub: Double?
    @State private var scrubFrom: Double?
    @State private var adjusting: Level?
    @State private var boosting = false
    @State private var feedback: Feedback?
    @State private var customScale: CGFloat?
    @State private var pinchStart: CGFloat?
    @State private var moveStart: CGSize?
    @State private var translation = CGSize.zero
    @State private var videoViewport = CGSize.zero
    @State private var settingsOpen = false
    @State private var stoppedForDeletion = false
    @State private var retryingInbox = false
    @State private var topBarHeight: CGFloat = 0
    @State private var viewingMarks: [ViewingMark] = []
    @State private var showingMarks = false
    @State private var previousIdle = false
    @State private var playerToken = UUID()
    @State private var haptic = 0
    @State private var panel: PlayerPanel?
    @State private var subtitles = SubtitleSession(
        onlineEnabled: UserDefaults.standard.object(forKey: SubtitleSession.enabledKey) as? Bool ?? true)
    private var subtitleMenu: Bool { controlTimer.menu == .subtitles }
    @State private var snapshotPath: URL?
    @State private var capturingMoment = false
    @State private var sharedFrame: SharedFrame?
    @State private var transfer: SourceTransfer?
    @State private var stream: VideoPlayback?
    @State private var snapshot = VideoSnapshot()
    @State private var sourceError: SwitchError?
    @State private var jump: Double = 0
    @State private var lastJump = Date.distantPast
    @State private var tier = FloatingSize.large
    @State private var windowPosition = FloatingPosition()
    @State private var tabPosition = FloatingPosition()
    @GestureState private var windowDrag: CGSize? = nil
    @GestureState private var tabDrag: CGSize? = nil
    @State private var floatingScrubbing = false

    private var librarySession: BeachSession? { inboxItem == nil ? session : nil }
    private var floating: Bool { allowFloating && session?.playerMode == .floating }
    private var stowed: Bool { allowFloating && session?.playerMode == .stowed }
    private var fullScreen: Bool { !floating && !stowed }
    private var cornerRadius: CGFloat { fullScreen ? 0 : (stowed ? 6 : 10) }

    private struct Level {
        let brightness: Bool
        let start: CGFloat
    }
    private struct Feedback: Identifiable {
        let id = UUID()
        let symbol: String
        let text: String
        var level: CGFloat?
    }
    private enum PlayerPanel: String, Identifiable {
        case speed, assistant, sources, diagnostics, frames, moments, audio
        var id: String { rawValue }
    }
    private struct SharedFrame: Identifiable {
        let id = UUID()
        let image: UIImage
    }

    private var controls: Bool {
        visible && !locked && !boosting && adjusting == nil && pinchStart == nil && moveStart == nil
    }
    private var ease: Animation? { reduceMotion ? nil : .smooth(duration: 0.21) }
    private var terminal: Bool { playback.ended || playback.failed || stoppedForDeletion }
    private var embyRelay: Bool { !isDirect && film.selectedSource != nil }

    private var surfaces: [PlaybackEngine] {
        if let transfer, playback.player !== transfer.player { return [playback.player, transfer.player] }
        return [playback.player]
    }

    private func screen(_ size: CGSize, zoom: CGFloat) -> some View {
        ForEach(surfaces, id: \.self) { engine in
            VideoSurface(player: engine, size: size)
                .frame(width: size.width, height: size.height)
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
                .scaleEffect(zoom)
                .offset(fullScreen ? translation : .zero)
                .allowsHitTesting(false)
                .opacity(engine === playback.player ? 1 : 0)
        }
    }

    private var videoLayer: some View {
            GeometryReader { screen in
                let size = screen.size
                let wide = size.width > size.height
                let fill = PlaybackGeometry.fillScale(video: playback.videoSize, screen: size)
                let zoom = fullScreen ? (customScale ?? rememberedScale(wide: wide, fill: fill)) : 1
                ZStack {
                    self.screen(size, zoom: zoom)
                    SystemVolumeControl(levels: levels)
                        .frame(width: 150, height: 32)
                        .offset(x: -size.width)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    PlayerGestures(onTap: { tap($0, twice: false) }, onDoubleTap: { tap($0, twice: true) },
                                   onHold: hold, onPan: pan,
                                   onZoom: { pinch($0, ended: $1, current: zoom, fill: fill, wide: wide) },
                                   onMove: { move($0, ended: $1, scale: zoom, size: size) },
                                   onReset: { if !locked && gestures.reset { setFill(false, wide: wide) } },
                                   floating: floating)
                        .frame(width: size.width, height: size.height)
                        .allowsHitTesting(!stoppedForDeletion)
                        .accessibilityHidden(true)
                    videoStatus(wide: wide)
                    if let feedback, scrub == nil && !terminal && !stowed {
                        badge(feedback)
                            .position(x: size.width / 2, y: floating ? size.height * 0.32 : max(80, size.height * 0.23))
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .onChange(of: size, initial: true) { _, size in
                    videoViewport = size
                    playback.player.mpv?.refreshSurface()
                    DispatchQueue.main.async {
                        playback.player.mpv?.refreshSurface()
                    }
                }
                .onChange(of: wide) { _, _ in
                    customScale = nil
                    translation = .zero
                    pinchStart = nil
                    cancelGestures()
                }
            }
            .ignoresSafeArea(edges: fullScreen ? .all : [])
    }

    @ViewBuilder private func videoStatus(wide: Bool) -> some View {
        if fullScreen {
            if terminal {
                endState
            } else if !playback.ready {
                VStack(spacing: 12) {
                    PlaybackLoading(direct: isDirect, stage: playback.loadingStage,
                                    received: playback.traffic.receivedText, rate: playback.traffic.rateText,
                                    emby: embyRelay, route: embyRoute)
                    if embyRelay, let routeAction, !locked {
                        Button(routeAction, systemImage: "arrow.uturn.backward") {
                            playback.stop()
                            onSwitchRoute()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else if playback.stalled {
                VStack(spacing: 12) {
                    PlayerBuffering(rate: showNetwork && (wide || !osdLandscapeOnly) ? playback.traffic.rateText : nil)
                    if !isDirect, let source = film.selectedSource, transfer == nil, !locked {
                        Button("切回直连", systemImage: "arrow.uturn.backward") { begin(source) }
                            .buttonStyle(.bordered)
                    }
                }
            }
        } else if floating {
            if terminal {
                Text(playback.failed ? "播放中断" : "播放完毕")
                    .font(.footnote.weight(.medium)).shadow(radius: 2).allowsHitTesting(false)
            } else if !playback.ready || playback.stalled {
                ProgressView().tint(.white).allowsHitTesting(false)
            }
        }
    }

    private var controlLayer: some View {
            GeometryReader { safe in
                let landscape = safe.size.width > safe.size.height
                let wide = landscape && safe.size.width >= 510
                if playback.ready && !controls && !terminal && !playback.stalled {
                    PlayerOSD(player: playback.player, playing: playback.playing,
                              speed: effectiveRate, position: playback.position,
                              duration: playback.duration, landscape: landscape, rateText: playback.traffic.rateText)
                        .padding(.horizontal, 14).padding(.top, 8)
                }
                let showControls = controls || terminal || !playback.ready
                VStack(spacing: 0) {
                    if showControls {
                        topBar(wide: wide, width: safe.size.width, landscape: landscape)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topBarHeight = $0 }
                            .transition(.opacity)
                    }
                    Spacer(minLength: 0)
                    if showControls && !terminal {
                        bottomBar(wide: wide, width: safe.size.width)
                            .transition(.opacity)
                    }
                }
                .frame(maxWidth: .infinity)
                .accessibilityHidden(controlTimer.menu != nil)
                if showControls {
                    if controlTimer.menu == .filmActions, librarySession != nil {
                        PlayerPopup(menu: .filmActions, width: 200, dismiss: dismissMenu) {
                            FilmActions(film: film, layout: .menu)
                        }
                    } else if controlTimer.menu == .more {
                        PlayerPopup(menu: .more, width: 252, dismiss: dismissMenu) {
                            ScrollView {
                                moreActions(wide: wide, width: safe.size.width, landscape: landscape)
                            }
                            .scrollBounceBehavior(.basedOnSize)
                        }
                    }
                } else if locked && visible {
                    lockButton
                        .padding(.horizontal, wide ? 14 : 12).padding(.bottom, 4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }
            }
            .allowsHitTesting(controls || terminal || !playback.ready || (locked && visible))
    }

    private func surface(in layout: FloatingLayout) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius).fill(.black)
                .ignoresSafeArea(edges: fullScreen ? .all : [])
            videoLayer
            if !stowed && playback.ready && !terminal, let text = subtitles.text(at: playback.position) {
                PlayerSubtitleText(text: text, controls: controls && !subtitleMenu, panelOpen: subtitleMenu,
                                   floating: floating)
            }
            if subtitleMenu {
                PlayerSubtitlePanel(session: subtitles, embedded: playback.subtitles,
                                    currentIndex: playback.player.vlc?.currentVideoSubTitleIndex ?? playback.player.mpv?.state.sid ?? -1,
                                    dismiss: dismissMenu)
                .transition(.opacity)
            } else if fullScreen {
                controlLayer
            } else if floating {
                if controls || terminal { floatingControls }
                windowGrip(in: layout)
            }
            if fullScreen, let inboxItem {
                let showBar = !subtitleMenu && (controls || terminal || !playback.ready)
                InboxPlayerErrors(item: inboxItem)
                    .padding(.top, showBar ? topBarHeight : 36)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .allowsHitTesting(false)
            }
            if let transfer {
                Color.black.opacity(0.48).ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView().tint(.white)
                    Text((transfer.relay ? "连接 Emby · " : "切换片源 · ") + PlaybackGeometry.timestamp(transfer.target))
                        .font(.subheadline.monospacedDigit())
                    Button("取消") { recover(transfer) }.padding(8)
                }
            }
        }
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
        .tint(Color.sea)
        .buttonStyle(.plain)
        .statusBarHidden(fullScreen)
        .persistentSystemOverlays(!fullScreen || (visible && !locked && !subtitleMenu) ? .automatic : .hidden)
        .animation(ease, value: controlTimer.menu)
        .animation(ease, value: controls)
        .animation(ease, value: locked)
        .sensoryFeedback(.impact(weight: .light), trigger: haptic)
    }

    // Keep the same VideoSurface mounted in all three modes, including the paused thumbnail.
    private var positionedPlayer: some View {
        GeometryReader { proxy in
            let safe = proxy.safeAreaInsets
            let area = CGRect(x: safe.leading, y: safe.top,
                              width: max(0, proxy.size.width - safe.leading - safe.trailing),
                              height: max(0, proxy.size.height - safe.top - safe.bottom - 56))
            let layout = FloatingLayout(bounds: area)
            let tab = tabPosition.frame(in: layout, tier: nil, drag: tabDrag)
            let window = windowPosition.frame(in: layout, tier: tier, drag: windowDrag)
            let frame = fullScreen ? CGRect(origin: .zero, size: proxy.size)
                : (stowed ? CGRect(x: tab.minX + 6, y: tab.minY + 6, width: 54, height: 32) : window)
            if stowed {
                RoundedRectangle(cornerRadius: 11).fill(.white)
                    .frame(width: tab.width, height: tab.height)
                    .shadow(color: .black.opacity(0.32), radius: 9, y: 3)
                    .position(x: tab.midX, y: tab.midY)
            }
            surface(in: layout)
                .frame(width: frame.width, height: frame.height)
                .allowsHitTesting(!stowed)
                .accessibilityHidden(stowed)
                .background {
                    if floating {
                        RoundedRectangle(cornerRadius: cornerRadius).fill(.black)
                            .shadow(color: .black.opacity(0.42), radius: 10, y: 4)
                    }
                }
                .position(x: frame.midX, y: frame.midY)
            if stowed {
                FloatingTab(onResume: { session?.playerMode = .floating }, onClose: closePlayer)
                    .highPriorityGesture(DragGesture(minimumDistance: 6, coordinateSpace: .global)
                        .updating($tabDrag) { drag, offset, _ in offset = drag.translation }
                        .onEnded { drag in
                            withAnimation(ease) { tabPosition.move(by: drag.translation, in: layout, tier: nil) }
                        })
                    .position(x: tab.midX, y: tab.midY)
            }
        }
    }

    private func windowGrip(in layout: FloatingLayout) -> some View {
        Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
            .font(.system(size: 14, weight: .semibold))
            .frame(width: 30, height: 26)
            .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
            .opacity(controls || windowDrag != nil ? 1 : 0.6)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .updating($windowDrag) { value, offset, _ in offset = value.translation }
                .onEnded { drag in
                    withAnimation(ease) { windowPosition.move(by: drag.translation, in: layout, tier: tier) }
                    controlTimer.restart()
                })
            .accessibilityLabel("移动小窗")
            .accessibilityAddTraits(.allowsDirectInteraction)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var floatingControls: some View {
        FloatingControls(playing: playback.playing, position: scrub ?? playback.position,
                         duration: playback.seekable ? playback.duration : 0,
                         swiping: scrub != nil, marks: viewingMarks, onMark: librarySession == nil ? nil : recordMark,
                         onToggle: {
                             if terminal { onRetry() } else { playback.toggle() }
                         }, onSeek: { playback.seek($0, precise: true); reveal() },
                         onStow: stow, onExpand: { session?.playerMode = .fullScreen },
                         onResize: resizeWindow, onScrubbing: { floatingScrubbing = $0; reveal() })
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
    }

    private func resizeWindow() {
        withAnimation(ease) { tier = tier.next }
        if gestures.doubleHaptic { haptic += 1 }
    }

    private func closePlayer() {
        abortTransfer()
        playback.stop()
        onClose()
    }

    private func stow() {
        guard inboxItem?.busy != true else { return }
        guard allowFloating, session != nil, playback.ready && !terminal else { closePlayer(); return }
        cancelGestures()
        playback.pause()
        session?.playerMode = .stowed
    }

    private var switching: some View {
        positionedPlayer
            .task(id: transfer?.id) {
                if let transfer { await handoff(transfer) }
            }
            .alert(item: $sourceError) { issue in
                let request = issue.request
                let relay = !issue.restart && !request.relay && isDirect
                let title = issue.restart ? "新片源无法跳到当前时间" : (request.relay ? "Emby 中转未能开始播放" : "未能打开新片源")
                return Alert(
                    title: Text(title),
                    message: Text(issue.restart ? "是否改为从头播放新片源？" : issue.detail ?? "已保留原片源。"),
                    primaryButton: .default(Text(issue.restart ? "从头播放" : relay ? "本次通过 Emby 播放" : "重试")) {
                        begin(request.source, preference: relay ? .relay : request.mode,
                              restart: issue.restart || request.restart, choice: request.choice)
                    },
                    secondaryButton: .cancel(Text("留在原片源")))
            }
    }

    private func begin(_ source: BeachSource, preference: EmbyPlaybackMode = .direct, restart: Bool = false,
                       choice: Film? = nil) {
        guard librarySession != nil, transfer == nil, playback.ready else { return }
        let position = playback.livePosition
        let playing = playback.playing
        cancelGestures()
        playback.pause()
        transfer = SourceTransfer(source: source, target: restart ? 0 : position, restart: restart, wasPlaying: playing,
                                  mode: preference, kernel: playback.player.kernel, choice: choice)
    }

    private func abortTransfer() {
        guard let request = transfer else { return }
        request.abort()
        playback.trackTeardown(of: request.player)
        transfer = nil
    }

    private func recover(_ request: SourceTransfer) {
        guard transfer === request else { return }
        abortTransfer()
        if request.wasPlaying && !terminal && librarySession?.erased == false { playback.player.play() }
        reveal()
    }

    private func handoff(_ request: SourceTransfer) async {
        guard let library = librarySession else { abortTransfer(); return }
        // URLSession's inactivity timeout alone cannot bound a slow trickle of response data.
        let deadline = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            guard transfer === request else { return }
            let restart = request.player.isPlaying && request.target > 0
            recover(request)
            sourceError = SwitchError(request: request, restart: restart, detail: "切换播放线路超时，已保留原片源。")
        }
        defer { deadline.cancel() }
        do {
            let target = request.choice ?? film
            let link = try await request.prepare(session: library, film: target, cacheMS: cacheMS)
            // Probe and seek can take seconds. Leave the old player in place if
            // the selected version disappeared before the handoff.
            let selected = try await library.sourceChoice(request.source, for: target)
            try Task.checkCancellation()
            guard transfer === request, phase == .active, !terminal, !library.erased else { recover(request); return }
            onStop(playback.position)
            subtitles.changedSource()
            playback.subtitleIndex = subtitles.vlcIndex
            playback.adopt(request, cacheMS: cacheMS)
            stream?.stop()
            stream = request.stream
            snapshot = VideoSnapshot()
            frames.prepare(url: stream?.url ?? link.url, direct: link.route == .direct)
            onSelect(selected, link, request.mode, request.restart)
            transfer = nil
            configureRemote()
            reveal()
        } catch {
            guard transfer === request else { return }
            recover(request)
            if !Task.isCancelled, !(error is CancellationError), !library.erased {
                let detail = (error as? BeachError)?.message
                sourceError = SwitchError(request: request, restart: (error as? SourceProbeError) == .cannotSeek,
                                          detail: detail.map { $0 + " 已保留原片源。" })
            }
        }
    }

    private var playerSheets: some View {
        switching
        .task(id: "\(film.id):\(film.selectedSource?.id ?? ""):\(librarySession?.markerRevision ?? 0)") {
            guard let library = librarySession else { return }
            let source = film.selectedSource?.id ?? ""
            do {
                let values = try await library.viewing.marks(filmID: film.id, sourceID: source)
                if !Task.isCancelled { viewingMarks = values }
            } catch {
                if !Task.isCancelled { viewingMarks = []; notify("exclamationmark.circle", "无法读取标记") }
            }
        }
        .sheet(isPresented: $showingMarks, onDismiss: { reveal() }) {
            NavigationStack {
                ViewingMarksList(marks: viewingMarks) { position in
                    if playback.seekable { playback.seek(position, precise: true); showingMarks = false }
                    else { notify("play.slash", "当前片源无法跳转") }
                }
                .toolbar { Button("完成") { showingMarks = false } }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $panel, onDismiss: { reveal() }) { detail in
            options(detail)
        }
        .sheet(item: $sharedFrame, onDismiss: { reveal() }) { frame in
            PlayerShareFrame(image: frame.image)
        }
        .task(id: snapshotPath) { await captureFrame() }
        .sheet(isPresented: $settingsOpen, onDismiss: { configureRemote(); reveal() }) {
            NavigationStack {
                PlayerSettings()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { settingsOpen = false }
                        }
                    }
            }
        }
    }

    private var subtitledPlayer: some View {
        playerSheets
            .task(id: playback.ready && !terminal) {
                guard librarySession != nil, playback.ready && !terminal else { return }
                await subtitles.match {
                    try await XunleiSubtitles.search(title: film.title, code: film.code ?? "")
                }
            }
            .task(id: terminal ? nil : subtitles.pending) {
                guard !terminal else { return }
                await subtitles.loadPending()
            }
            .onChange(of: subtitles.vlcIndex) { _, index in
                playback.subtitleIndex = index
                playback.applySubtitles()
            }
            .onChange(of: subtitles.delayTenths) { _, tenths in
                playback.subtitleDelay = tenths
                playback.applySubtitles()
            }
            .onChange(of: subtitles.error) { _, error in
                if let error, !subtitleMenu { notify("captions.bubble", error) }
            }
    }

    private func startVideo() async {
        guard librarySession?.erased != true else { return }
        let candidate: VideoPlayback?
        do {
            candidate = allowSegments && embyRoute?.hls != true
                ? try await librarySession?.videos.open(url: url, film: film, direct: isDirect) : nil
        } catch { return }
        guard !Task.isCancelled, librarySession?.erased != true else { candidate?.stop(); return }
        stream = candidate
        let mediaURL = candidate?.url ?? url
        if librarySession == nil, subtitles.onlineEnabled {
            subtitles = SubtitleSession(onlineEnabled: false)
        }
        playback.speed = Float(rate)
        playback.start(mediaURL, direct: isDirect, at: startAt, pendingStart: pendingStart, cacheMS: cacheMS,
                       bitrate: film.selectedSource?.bitrate, disk: candidate != nil, userAgent: customUserAgent,
                       inbox: inboxItem != nil, progress: onProgress)
        frames.prepare(url: mediaURL, direct: isDirect, userAgent: customUserAgent)
        if inboxItem != nil, phase == .background { playback.background(continueAudio: backgroundAudio) }
        configureRemote()
        while !terminal && playback.firstFrameMS == nil {
            let paused = phase != .active || stowed || (playback.ready && !playback.playing)
            do { try await Task.sleep(for: .milliseconds(paused ? 500 : 50)) } catch { return }
            playback.recordFirstPicture()
        }
    }

    private func sampleVideo() async {
        if let current = stream, let library = librarySession {
            let status = await library.videos.sample(current, position: playback.position, duration: playback.duration,
                active: phase == .active && playback.ready && playback.playing && transfer == nil && !terminal && !stowed,
                scrubbing: scrub != nil)
            guard current === stream, !Task.isCancelled else { return }
            snapshot = status
            playback.sampleTraffic(downloaded: status.downloaded)
        } else if phase == .active && (controls || showNetwork || panel == .diagnostics || !playback.advanced) {
            playback.sampleTraffic()
        }
    }

    private var playbackLifecycle: some View {
        subtitledPlayer
        .onAppear {
            session?.registerActivePlayer(playerToken)
            previousIdle = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .task { await startVideo() }
        .task {
            guard playback.player.kernel == .mpv else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                playback.tickMPV()
            }
        }
        .task(id: playback.firstFrameMS == nil ? nil : ObjectIdentifier(playback.player)) {
            // Both engines can report ready before the first decoded frame.
            guard playback.firstFrameMS != nil, let library = librarySession, library.playing?.id == film.id else { return }
            do {
                try await library.videos.didDisplay(filmID: film.id, stream: stream)
            } catch is CancellationError {
                return
            } catch {
                notify("exclamationmark.circle", "清理旧视频缓存失败，可在「清除缓存」中重试")
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = previousIdle
            if independentBrightness { levels.restoreBrightness() }
            remote.end()
            abortTransfer()
            let token = playerToken
            let owner = session
            var remaining = 2
            let finished: @MainActor () -> Void = {
                remaining -= 1
                if remaining == 0 { owner?.unregisterActivePlayer(token) }
            }
            frames.reset(completion: finished)
            stream?.stop()
            stream = nil
            playback.stop(completion: finished)
            onStop(playback.position)
            if inboxItem != nil {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        .task {
            if embyRoute != nil {
                var start = ProcessInfo.processInfo.systemUptime
                var startup = RelayStartup()
                while !terminal {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    if playback.hasPicture && playback.advanced { return }
                    if (playback.ready && !playback.playing) || phase != .active || transfer != nil || stowed {
                        start = ProcessInfo.processInfo.systemUptime
                        startup = RelayStartup()
                        continue
                    }
                    let elapsed = ProcessInfo.processInfo.systemUptime - start
                    if startup.expired(elapsed: elapsed, downloaded: playback.traffic.total, decoding: playback.ready) {
                        playback.checkStartup(requirePicture: true)
                        return
                    }
                }
            } else {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                playback.checkStartup()
            }
        }
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                await sampleVideo()
                playback.checkPlayback()
                updateRemote()
            }
        }
    }

    private var previewLifecycle: some View {
        playbackLifecycle
        .onChange(of: fullTimeline) { _, enabled in
            if !enabled && panel == .frames { panel = nil }
        }
        .onChange(of: scrub) { _, target in
            if let target, fullScreen, previewEnabled, phase == .active, !terminal {
                frames.request(seconds: target, duration: playback.duration, waitForRest: scrubFrom != nil)
            } else {
                frames.hide()
            }
        }
    }

    private var playbackState: some View {
        previewLifecycle
        .onChange(of: phase) { _, next in
            guard !stoppedForDeletion else { return }
            if next != .active { cancelGestures() }
            if next == .background {
                if let transfer { recover(transfer) }
                if let mpv = playback.player.mpv, mpv.inPictureInPicture {
                    mpv.useBackgroundPiP()
                } else if !stowed {
                    playback.background(continueAudio: backgroundAudio)
                }
                if independentBrightness { levels.restoreBrightness() }
            } else if next == .active {
                playback.foreground(resume: resumeForeground && !stowed)
            }
        }
        .onChange(of: session?.playerMode) { old, mode in
            guard allowFloating else { return }
            controlTimer.menu = nil
            cancelGestures()
            floatingScrubbing = false
            if mode == .stowed {
                remote.end()
                if independentBrightness { levels.restoreBrightness() }
            } else {
                if old == .stowed && !terminal {
                    playback.player.play()
                    configureRemote()
                }
                reveal()
            }
            updateIdleTimer()
            playback.player.mpv?.refreshSurface()
            if mode == .fullScreen || mode == .floating {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    playback.player.mpv?.refreshSurface()
                }
            }
        }
        .onChange(of: playback.playing) { _, playing in
            if playing && stowed { playback.pause() }
            updateIdleTimer()
            if !playing { hold(false, 0) }
            updateRemote()
            reveal()
        }
        .onChange(of: idleAfterPause) { _, _ in updateIdleTimer() }
    }

    private func updateIdleTimer() {
        guard inboxItem == nil || session?.playing == nil else { return }
        UIApplication.shared.isIdleTimerDisabled = previousIdle || (!stowed && !stoppedForDeletion && (playback.playing || !idleAfterPause))
    }

    var body: some View {
        playbackState
        .onChange(of: gestures.rememberZoom) { _, enabled in
            if !enabled {
                portraitFill = false
                landscapeFill = false
                savedPortraitZoom = 0
                savedLandscapeZoom = 0
            }
        }
        .onChange(of: terminal) { _, ended in
            if ended {
                abortTransfer()
                frames.reset()
                let bypass = playback.failed && !playback.advanced && stream != nil && allowSegments
                    && !(embyRelay && playback.startupTimedOut)
                stream?.stop()
                stream = nil
                onStop(playback.position)
                remote.end()
                if playback.failed && canFallback {
                    let position = playback.advanced ? playback.position : startAt
                    playback.stop()
                    onFallback(position)
                    return
                }
                if bypass {
                    playback.stop()
                    onBypass()
                    return
                }
                locked = false
                panel = nil
                controlTimer.menu = nil
                cancelGestures()
                reveal()
            }
        }
        .onChange(of: orientation.denied) { _, denied in
            if denied { notify("rotate.right", "无法切换方向") }
        }
        .task(id: controlTimer.id) {
            guard let countdown = controlTimer.id, hideDelay > 0 else { return }
            do { try await Task.sleep(for: .seconds(hideDelay)) } catch { return }
            guard !Task.isCancelled, controlTimer.id == countdown else { return }
            if !voiceOver && inboxItem?.busy != true && (playback.playing || locked) && scrub == nil && !floatingScrubbing && panel == nil && !showingMarks && !settingsOpen && sharedFrame == nil {
                withAnimation(ease) { visible = false }
            }
        }
        .task(id: feedback?.id) {
            do { try await Task.sleep(for: .milliseconds(900)) } catch { return }
            if adjusting == nil && !boosting && pinchStart == nil {
                withAnimation(ease) { feedback = nil }
            }
        }
    }

    private func reveal() {
        visible = true
        controlTimer.restart()
    }

    private func dismissMenu() {
        controlTimer.menu = nil
        visible = true
    }

    private func notify(_ symbol: String, _ text: String, level: CGFloat? = nil) {
        feedback = Feedback(symbol: symbol, text: text, level: level)
    }

    private var effectiveRate: Float { boosting ? playback.player.rate : playback.speed }

    private func configureRemote() {
        guard !terminal else { return }
        let engine = playback
        let pending = $transfer
        remote.begin(title: title,
                     toggle: { [weak engine] in
                         guard pending.wrappedValue == nil else { return }
                         engine?.toggle()
                     },
                     seek: { [weak engine] position in
                         guard pending.wrappedValue == nil else { return }
                         engine?.seek(position)
                     },
                     skip: { [weak engine] step in
                         guard pending.wrappedValue == nil, let engine else { return }
                         engine.seek(engine.position + step)
                     })
        updateRemote()
    }

    private func updateRemote() {
        guard !stowed else { return }
        remote.update(playing: playback.playing, position: playback.position,
                      duration: playback.duration, speed: effectiveRate)
    }

    private func tap(_ x: CGFloat, twice: Bool) {
        if floating {
            if twice { resizeWindow() }
            else if visible { visible = false }
            else { reveal() }
            return
        }
        guard !terminal else { return }
        if locked { reveal(); return }
        let edge = x < 0.33 || x > 0.67
        let action = twice ? (edge ? gestures.doubleEdges : gestures.doubleCenter)
                           : (edge ? gestures.singleEdges : gestures.singleCenter)
        switch action {
        case .controls:
            if visible { withAnimation(ease) { visible = false } }
            else { reveal() }
        case .toggle:
            guard playback.ready else { return }
            playback.toggle()
        case .seek:
            guard playback.seekable else { return }
            skip(Double(x < 0.5 ? -backward : forward), tactile: false)
        case .speed:
            guard playback.ready else { return }
            let target = Float(x < 0.5 ? gestures.leftRate : gestures.rightRate)
            let previous = Float(rate) == target ? Float(1) : Float(rate)
            playback.speed = playback.speed == target ? previous : target
            notify("forward.fill", "\(playback.speed.formatted())×")
        case .none: return
        }
        if twice && gestures.doubleHaptic { haptic += 1 }
    }

    private func skip(_ step: Double, tactile: Bool = true) {
        guard playback.seekable else { return }
        let now = Date()
        jump = now.timeIntervalSince(lastJump) < 0.85 && jump.sign == step.sign ? jump + step : step
        lastJump = now
        playback.seek(playback.position + step)
        if jumpHint { notify(step > 0 ? "forward.fill" : "backward.fill", "\(Int(abs(jump))) 秒") }
        if tactile { haptic += 1 }
        controlTimer.restart()
    }

    private func hold(_ down: Bool, _ x: CGFloat) {
        if down {
            guard !locked, playback.playing, !boosting else { return }
            let target = Float(x < 0.5 ? gestures.leftRate : gestures.rightRate)
            playback.setRate(target)
            boosting = true
            notify("forward.fill", "\(target.formatted())×")
            if gestures.holdHaptic { haptic += 1 }
        } else if boosting {
            playback.setRate(playback.speed)
            boosting = false
            feedback = nil
            controlTimer.restart()
        }
    }

    private func pan(_ event: PlayerPan) {
        switch event {
        case let .began(horizontal, brightness):
            guard !locked, playback.ready, phase == .active else { return }
            if horizontal {
                guard floating || gestures.horizontal, playback.seekable else { return }
                scrubFrom = playback.position
                scrub = playback.position
                reveal()
            } else {
                guard floating || (brightness ? gestures.brightness : gestures.volume) else { return }
                adjusting = Level(brightness: brightness, start: brightness ? levels.brightness : levels.volume)
            }
        case let .changed(x, y):
            guard !locked, playback.ready, phase == .active else { return }
            if let origin = scrubFrom {
                scrub = PlaybackGeometry.scrub(from: origin, by: x, duration: playback.duration,
                                               sensitivity: gestures.swipeSensitivity)
            } else if let level = adjusting {
                let value = min(1, max(0, level.start - y * (floating ? 1 : 1.55)))
                if level.brightness { levels.brightness = value }
                else { levels.volume = value }
                let symbol = level.brightness ? "sun.max.fill" : (value == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                notify(symbol, "\(Int((value * 100).rounded()))%", level: value)
            }
        case let .ended(interrupted):
            // A gesture can outlive the ready state or be cancelled while locking.
            let cancelled = interrupted || locked || !playback.ready || phase != .active
            if scrubFrom != nil {
                finishScrub(cancelled: cancelled)
                return
            }
            if let level = adjusting, cancelled {
                if level.brightness { levels.brightness = level.start } else { levels.volume = level.start }
            }
            adjusting = nil
            if let current = feedback { notify(current.symbol, current.text, level: current.level) }
            controlTimer.restart()
        }
    }

    private func cancelGestures() {
        frames.hide()
        hold(false, 0)
        if let moveStart { translation = moveStart }
        moveStart = nil
        adjusting = nil
        scrub = nil
        scrubFrom = nil
        feedback = nil
        pinchStart = nil
    }

    private func finishScrub(cancelled: Bool) {
        let target = scrub
        let fromPan = scrubFrom != nil
        scrubFrom = nil
        scrub = nil
        frames.hide()
        reveal()
        guard !cancelled, phase == .active, let target else { return }
        if fromPan && gestures.panHaptic { haptic += 1 }
        playback.seek(target, precise: true)
    }

    private func rememberedScale(wide: Bool, fill: CGFloat) -> CGFloat {
        guard gestures.rememberZoom else { return 1 }
        let saved = wide ? savedLandscapeZoom : savedPortraitZoom
        if saved > 1 { return min(CGFloat(saved), max(fill, 3)) }
        return (wide ? landscapeFill : portraitFill) ? fill : 1
    }

    private func move(_ delta: CGSize, ended: Bool, scale: CGFloat, size: CGSize) {
        guard !locked, gestures.move, playback.ready else { return }
        if moveStart == nil { moveStart = translation }
        let start = moveStart ?? .zero
        let limitX = max(0, scale - 1) * size.width / 2
        let limitY = max(0, scale - 1) * size.height / 2
        translation = CGSize(width: max(-limitX, min(limitX, start.width + delta.width)),
                             height: max(-limitY, min(limitY, start.height + delta.height)))
        if ended { moveStart = nil; controlTimer.restart() }
    }

    private func pinch(_ factor: CGFloat, ended: Bool, current: CGFloat, fill: CGFloat, wide: Bool) {
        guard !locked, playback.ready, gestures.pinch else { return }
        if pinchStart == nil { pinchStart = current }
        let target = PlaybackGeometry.zoom((pinchStart ?? current) * factor, fill: fill, snap: ended)
        if ended {
            pinchStart = nil
            if target == 1 || target == fill {
                setFill(target > 1, wide: wide, scale: fill)
                return
            }
            if gestures.rememberZoom {
                if wide { savedLandscapeZoom = Double(target) }
                else { savedPortraitZoom = Double(target) }
            }
        }
        customScale = target
        notify("viewfinder", String(format: "%.2f×", target))
        controlTimer.restart()
    }

    private func setFill(_ fill: Bool, wide: Bool, scale: CGFloat = 1) {
        withAnimation(ease) {
            if gestures.rememberZoom {
                if wide { landscapeFill = fill; savedLandscapeZoom = 0 }
                else { portraitFill = fill; savedPortraitZoom = 0 }
                customScale = nil
            } else { customScale = fill ? scale : 1 }
            translation = .zero
        }
        haptic += 1
        controlTimer.restart()
        notify(fill ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left",
               fill ? "铺满屏幕" : "原始比例")
    }

    private func tool(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19, weight: .medium))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .help(label)
    }

    private func inboxActions(_ item: InboxItem) -> some View {
        InboxTaskActions(item: item, compact: true, beforeDelete: {
            playback.stop()
            stoppedForDeletion = true
            updateIdleTimer()
        }, onDeleted: closePlayer)
        .disabled(retryingInbox)
        .buttonStyle(.bordered)
        .tint(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .frame(minHeight: 28)
    }

    private func networkInTopBar(wide: Bool, width: CGFloat) -> Bool {
        wide && width >= (inboxItem == nil ? 620 : 860)
    }

    private func topBar(wide: Bool, width: CGFloat, landscape: Bool) -> some View {
        let fill = PlaybackGeometry.fillScale(video: playback.videoSize, screen: videoViewport)
        let enlarged = (customScale ?? rememberedScale(wide: landscape, fill: fill)) > 1.001
        let inlineActions = wide && width >= 620
        return VStack(spacing: 0) {
            PlayerStatusLine(title: showTitle ? title : "")
                .padding(.horizontal, 10)
            if let inboxItem, !inlineActions {
                inboxActions(inboxItem)
            }
            HStack(spacing: wide ? 6 : 0) {
                tool("xmark", allowFloating && playback.ready ? "暂停并收起" : "退出播放", action: stow)
                    .disabled(inboxItem?.busy == true)
                if librarySession != nil && film.selectedSource != nil {
                    Button { panel = .sources } label: {
                        Text("片源").font(.subheadline.weight(.semibold)).lineLimit(1)
                            .minimumScaleFactor(0.7).frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("切换片源")
                }
                PlayerRoutePicker().frame(width: 44, height: 44)
                Spacer(minLength: 0)
                if playback.ready && networkInTopBar(wide: wide, width: width) && showNetwork && !playback.stalled {
                    networkStatus.padding(.trailing, 6)
                }
                if let inboxItem, inlineActions {
                    inboxActions(inboxItem).layoutPriority(1)
                }
                if showScale && wide {
                    tool(enlarged ? "arrow.down.right.and.arrow.up.left.circle" : "arrow.up.left.and.arrow.down.right.circle",
                         enlarged ? "原始比例" : "铺满屏幕") { setFill(!enlarged, wide: wide, scale: fill) }
                        .disabled(!playback.ready)
                }
                if showRotate && width >= 352 {
                    tool("arrow.triangle.2.circlepath", "旋转屏幕") { orientation.toggle(landscape: landscape) }
                }
                if showSpeed {
                    tool("speedometer", "播放速度") { panel = .speed }
                        .accessibilityValue("\(playback.speed.formatted()) 倍")
                }
                if showSubtitles { tool("captions.bubble", "字幕") { controlTimer.menu = .subtitles } }
                tool("ellipsis.circle", "更多") { controlTimer.menu = .more }
            }
        }
        .padding(.horizontal, wide ? 14 : 12)
        .padding(.top, 2)
        .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
        .background(edgeShade(top: true))
    }

    private func captureFrame() async {
        guard let path = snapshotPath else { return }
        defer {
            try? FileManager.default.removeItem(at: path)
            snapshotPath = nil
        }
        if let mpv = playback.player.mpv {
            guard phase == .active, let image = await mpv.snapshot(), !Task.isCancelled,
                  playback.player.mpv === mpv, phase == .active else {
                notify("camera", "当前画面无法截图")
                return
            }
            sharedFrame = SharedFrame(image: image)
            haptic += 1
            return
        }
        guard phase == .active, let vlc = playback.player.vlc, BeachSaveSnapshot(vlc, path.path, 0) else {
            notify("camera", "当前画面无法截图")
            return
        }
        for _ in 0..<30 {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard !Task.isCancelled, !terminal else { return }
            guard let data = try? Data(contentsOf: path), let image = UIImage(data: data) else { continue }
            sharedFrame = SharedFrame(image: image)
            haptic += 1
            return
        }
        notify("camera", "当前画面无法截图")
    }

    private func saveMoment() {
        guard let library = librarySession, let source = film.selectedSource, playback.ready, !terminal, transfer == nil,
              !capturingMoment, snapshotPath == nil else { return }
        let mark = ViewingMark(id: UUID(), date: Date(), filmID: film.id, sourceID: source.id,
                               title: film.title, position: max(0, playback.livePosition))
        capturingMoment = true
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(mark.id.uuidString + ".png")
        let mpv = playback.player.mpv
        let requested = phase == .active && (playback.player.vlc.map { BeachSaveSnapshot($0, path.path, 480) } ?? false)
        Task {
            defer {
                try? FileManager.default.removeItem(at: path)
                capturingMoment = false
            }
            var jpeg: Data?
            if let mpv, phase == .active, let image = await mpv.snapshot() {
                let thumb = await image.byPreparingThumbnail(ofSize: CGSize(width: 480, height: 480))
                jpeg = thumb?.jpegData(compressionQuality: 0.8)
                if (jpeg?.count ?? 0) > 256 * 1024 { jpeg = nil }
            }
            for _ in 0..<(requested ? 25 : 0) {
                try? await Task.sleep(for: .milliseconds(80))
                if let data = try? Data(contentsOf: path), let image = UIImage(data: data) {
                    jpeg = image.jpegData(compressionQuality: 0.8)
                    if (jpeg?.count ?? 0) > 256 * 1024 { jpeg = nil }
                    break
                }
            }
            do {
                try await library.viewing.addMoment(mark, jpeg: jpeg)
                library.momentRevision += 1
                haptic += 1
                let text = jpeg == nil ? "已保存时间点" : "已收藏精彩时刻"
                notify("bookmark.fill", text + " · " + PlaybackGeometry.timestamp(mark.position))
            } catch { notify("exclamationmark.circle", "精彩时刻保存失败") }
        }
    }

    private func recordMark() {
        guard let library = librarySession, playback.ready, !terminal, transfer == nil else { return }
        let mark = ViewingMark(id: UUID(), date: Date(), filmID: film.id,
                               sourceID: film.selectedSource?.id ?? "", title: film.title,
                               position: max(0, playback.livePosition))
        Task {
            do {
                try await library.viewing.add(mark)
                library.marksChanged()
                haptic += 1
                notify("heart.fill", PlaybackGeometry.timestamp(mark.position))
                reveal()
            } catch { notify("exclamationmark.circle", "标记保存失败") }
        }
    }

    private func menuAction(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button {
            dismissMenu()
            action()
        } label: {
            Label(title, systemImage: symbol)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
    }

    private func moreActions(wide: Bool, width: CGFloat, landscape: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if librarySession != nil {
                menuAction("爱心记录（\(viewingMarks.count)）", "heart.text.square") { showingMarks = true }
                menuAction("本片精彩时刻", "bookmark.fill") { panel = .moments }
                    .disabled(film.selectedSource == nil || transfer != nil)
            }
            if !wide {
                if fullTimeline {
                    menuAction("全片画面", "rectangle.grid.2x2") { panel = .frames }
                        .disabled(!canBrowseFrames)
                }
                if showScale {
                    let fill = PlaybackGeometry.fillScale(video: playback.videoSize, screen: videoViewport)
                    let enlarged = (customScale ?? rememberedScale(wide: landscape, fill: fill)) > 1.001
                    menuAction(enlarged ? "原始比例" : "铺满屏幕", "arrow.up.left.and.arrow.down.right") {
                        setFill(!enlarged, wide: landscape, scale: fill)
                    }.disabled(!playback.ready)
                }
            }
            if width < 352 {
                if showRotate {
                    menuAction("旋转屏幕", "arrow.triangle.2.circlepath") { orientation.toggle(landscape: landscape) }
                }
                if showLock {
                    menuAction("锁定控制", "lock.open") { locked = true }.disabled(!playback.ready)
                }
                if librarySession != nil {
                    menuAction("添加爱心记录", "heart.badge.plus", action: recordMark)
                        .disabled(!playback.ready || terminal || transfer != nil)
                }
            }
            if librarySession != nil && width < 440 {
                menuAction("收藏精彩时刻", "bookmark", action: saveMoment).disabled(!canSaveMoment)
            }
            menuAction("截取当前画面", "camera") {
                snapshotPath = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString + ".png")
            }
            .disabled(!playback.ready || snapshotPath != nil || capturingMoment)
            Divider()
            if playback.ready, !terminal, !audioTracks.isEmpty {
                menuAction("音轨", "waveform") { panel = .audio }
            }
            if let mpv = playback.player.mpv, playback.ready, !terminal {
                if MPVPictureInPicture.supported {
                    menuAction(mpv.inPictureInPicture ? "退出画中画" : "系统画中画", "pip") {
                        mpv.togglePiP(onStop: { [weak playback] in
                            if UIApplication.shared.applicationState == .background {
                                let audio = UserDefaults.standard.bool(forKey: "beach.play.backgroundAudio")
                                playback?.background(continueAudio: audio)
                            }
                        }, onError: { notify("pip", "当前画面无法开启画中画") })
                    }.disabled(transfer != nil)
                }
            }
            menuAction("播放信息", "waveform.path.ecg") { panel = .diagnostics }
            if librarySession != nil {
                menuAction("播放器设置", "gearshape") { settingsOpen = true }
                menuAction("AI 助手", "sparkles") { panel = .assistant }
            }
            if playback.ready && !terminal && !showPlay {
                menuAction(playback.playing ? "暂停" : "播放", playback.playing ? "pause" : "play") {
                    playback.toggle()
                }
            }
            Divider()
            Label(embyRoute?.label ?? (isDirect ? "STRM 直连" : "经 Beach 中转"), systemImage: "network")
                .font(.footnote).foregroundStyle(.secondary).padding(.vertical, 10)
            if let routeAction {
                menuAction(routeAction, isDirect ? "server.rack" : "arrow.uturn.backward") {
                    if playback.ready, let source = film.selectedSource { begin(source, preference: isDirect ? .relay : .direct) }
                    else { playback.stop(); onSwitchRoute() }
                }
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
    }

    private var lockButton: some View {
        tool(locked ? "lock.fill" : "lock.open", locked ? "解除锁定" : "锁定控制") {
            locked.toggle()
            haptic += 1
            reveal()
        }
        .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
    }

    private func transport(wide: Bool) -> some View {
        HStack(spacing: wide ? 24 : 8) {
            if showSkip { jumpButton(-Double(backward)) }
            if showPlay {
                Image(systemName: playback.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 25, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 48, height: 44)
                    .contentShape(Rectangle())
                    .gesture(LongPressGesture(minimumDuration: 0.6)
                        .exclusively(before: TapGesture())
                        .onEnded { result in
                            if case .first = result, gestures.holdExit {
                                stow()
                            } else { playback.toggle() }
                        })
                    .accessibilityLabel(playback.playing ? "暂停" : "播放")
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { playback.toggle() }
            }
            if showSkip { jumpButton(Double(forward)) }
        }
        .disabled(!playback.ready)
        .opacity(playback.ready ? 1 : 0.55)
    }

    private func jumpButton(_ seconds: Double) -> some View {
        Button { skip(seconds) } label: {
            Image(systemName: seconds > 0 ? "forward.end.fill" : "backward.end.fill")
                .font(.system(size: 20, weight: .medium))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .disabled(!playback.seekable)
        .accessibilityLabel((seconds > 0 ? "前进" : "后退") + "\(Int(abs(seconds)))秒")
    }

    private var canBrowseFrames: Bool {
        playback.seekable && transfer == nil && film.selectedSource != nil &&
            FrameTimeline(duration: playback.duration, interval: frameInterval) != nil
    }

    private var canSaveMoment: Bool {
        playback.ready && !terminal && transfer == nil && !capturingMoment &&
            snapshotPath == nil && film.selectedSource != nil
    }

    private func transportRow(wide: Bool, width: CGFloat) -> some View {
        HStack(spacing: 0) {
            HStack(spacing: wide ? 6 : 0) {
                if librarySession != nil {
                    tool("film", "影片操作与片单") { controlTimer.menu = .filmActions }
                }
                if width >= 352 && showLock { lockButton.disabled(!playback.ready) }
                if librarySession != nil && (wide || width >= 440) {
                    tool("bookmark", "收藏精彩时刻", action: saveMoment)
                        .disabled(!canSaveMoment)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            transport(wide: wide).fixedSize()
            HStack(spacing: wide ? 6 : 0) {
                if wide && fullTimeline {
                    tool("rectangle.grid.2x2", "全片画面") { panel = .frames }
                        .disabled(!canBrowseFrames)
                }
                if librarySession != nil && width >= 352 {
                    ViewingMarkButton(action: recordMark)
                        .disabled(!playback.ready || terminal || transfer != nil)
                        .contextMenu {
                            Button("爱心记录（\(viewingMarks.count)）", systemImage: "heart.text.square") { showingMarks = true }
                        }
                }
                if allowFloating, let session {
                    tool("pip.enter", "小窗播放") {
                        guard inboxItem?.busy != true else { return }
                        session.playerMode = .floating
                    }
                    .disabled(!playback.ready || terminal || inboxItem?.busy == true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var networkStatus: some View {
        let ahead = stream == nil ? max(0, playback.bufferedEnd - playback.position)
            : snapshot.ahead(position: playback.position, duration: playback.duration)
        return HStack(spacing: 8) {
            Text("↓ " + (playback.traffic.rateText ?? "– KB/s"))
            if ahead >= 0.05 {
                Text("缓冲约 \(ahead, specifier: "%.1f") 秒").foregroundStyle(.white.opacity(0.8))
            }
        }.font(.caption.weight(.medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.76)
    }

    private func bottomBar(wide: Bool, width: CGFloat) -> some View {
        VStack(spacing: 0) {
            if playback.ready && showNetwork && !playback.stalled &&
                !networkInTopBar(wide: wide, width: width) && (wide || !osdLandscapeOnly) {
                networkStatus.frame(maxWidth: .infinity, alignment: .trailing)
                    .opacity(scrub == nil ? 1 : 0)
            }
            PlayerTimeline(position: playback.position, duration: playback.duration,
                           bufferedEnd: playback.bufferedEnd, cached: stream == nil ? nil : snapshot.ranges,
                           marks: viewingMarks,
                           seekable: playback.seekable, preview: $scrub,
                           frames: frames, showPreview: previewEnabled, previewOrigin: scrubFrom,
                           onEnd: finishScrub, onStep: { skip($0) })
                .padding(.horizontal, 8)
                .zIndex(1)
            transportRow(wide: wide, width: width)
        }
        .padding(.horizontal, wide ? 14 : 12)
        .padding(.bottom, 4)
        .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
        .background(edgeShade(top: false))
    }

    private func edgeShade(top: Bool) -> some View {
        LinearGradient(colors: [.black.opacity(0.8), .clear], startPoint: top ? .top : .bottom,
                       endPoint: top ? .bottom : .top)
            .padding(top ? .bottom : .top, -34)
            .ignoresSafeArea().allowsHitTesting(false)
    }

    private func badge(_ value: Feedback) -> some View {
        HStack(spacing: 10) {
            Image(systemName: value.symbol)
            if let level = value.level {
                let width: CGFloat = floating ? 60 : 100
                Capsule().fill(.white.opacity(0.3)).frame(width: width, height: 4)
                    .overlay(alignment: .leading) { Capsule().fill(.white).frame(width: level * width) }
            }
            Text(value.text).monospacedDigit()
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 18).frame(height: 40)
        .background(.black.opacity(0.64), in: Capsule())
    }

    private var endState: some View {
        VStack(spacing: 14) {
            if stoppedForDeletion {
                Text(inboxItem?.busy == true ? "正在删除…" : "播放已停止").font(.headline)
            } else {
                Text(playback.failed ? (embyRelay && playback.startupTimedOut ? "Emby 中转连接超时" : "无法播放，请检查网络或片源") : "播放完毕")
                    .font(.headline)
            }
            if playback.failed && showStartup && !stoppedForDeletion {
                Text(playback.traffic.hasData
                     ? "已接收 \(playback.traffic.receivedText ?? "")，播放中断"
                     : "尚未收到视频数据")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            Button {
                if let inboxItem {
                    retryingInbox = true
                    playback.stop { [playback] in
                        guard !inboxItem.deleted else { return }
                        onProgress(playback.effectivePosition, playback.duration, playback.ended, 0, 0, [:])
                        onRetry()
                    }
                } else {
                    playback.stop()
                    onRetry()
                }
            } label: {
                Label(playback.failed || stoppedForDeletion ? "重新连接" : "重新播放", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .disabled(retryingInbox || inboxItem?.busy == true || inboxItem?.deleted == true || inboxItem?.task.playable == false)
            .foregroundStyle(.black)
            if playback.failed, let routeAction {
                Button(routeAction) {
                    playback.stop()
                    onSwitchRoute()
                }
            }
        }
    }

    private func jumpToMoment(_ seconds: Double) {
        panel = nil
        guard playback.seekable, seconds < playback.duration else {
            notify("play.slash", "当前片源无法跳到该时间点")
            return
        }
        playback.seek(seconds, precise: true)
    }

    private var audioTracks: [PlayerTrack] {
        if let mpv = playback.player.mpv {
            return mpv.state.audio.map { PlayerTrack(id: $0.id, name: $0.name) }
        }
        guard let vlc = playback.player.vlc else { return [] }
        let indexes: [Any]? = vlc.audioTrackIndexes
        let names: [Any]? = vlc.audioTrackNames
        return zip(indexes ?? [], names ?? []).compactMap { index, label in
            guard let id = index as? NSNumber, id.int32Value >= 0, let name = label as? String else { return nil }
            return PlayerTrack(id: id.int32Value, name: name)
        }
    }

    @ViewBuilder private func options(_ detail: PlayerPanel) -> some View {
        if detail == .frames || (detail == .moments && librarySession != nil), let source = film.selectedSource {
            NavigationStack {
                Group {
                    if detail == .frames, let timeline = FrameTimeline(duration: playback.duration, interval: frameInterval) {
                        FrameBrowser(film: film, source: source, url: stream?.url ?? url, direct: isDirect,
                                     timeline: timeline, userAgent: customUserAgent, allowSaving: librarySession != nil,
                                     playback: playback, jump: jumpToMoment)
                            .id(source.id)
                            .id(frameInterval)
                    } else if detail == .moments, librarySession != nil {
                        MomentsGallery(filmID: film.id, sourceID: source.id, seek: jumpToMoment)
                    }
                }
                .toolbar { Button("完成") { panel = nil } }
            }
            .presentationDetents([.medium, .large])
        } else if detail == .audio {
            NavigationStack {
                List(audioTracks) { track in
                    Button {
                        playback.player.mpv?.selectAudio(track.id)
                        playback.player.vlc?.currentAudioTrackIndex = track.id
                        panel = nil
                    } label: {
                        HStack {
                            Text(track.name).foregroundStyle(.primary)
                            Spacer()
                            if (playback.player.mpv?.state.aid ?? playback.player.vlc?.currentAudioTrackIndex) == track.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
                .navigationTitle("音轨")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { panel = nil } }
            }
            .presentationDetents([.medium, .large])
        } else if detail == .diagnostics {
            PlayerDiagnostics(playback: playback, snapshot: $snapshot,
                              route: embyRoute?.label ?? (isDirect ? "视频直连" : "经 Beach 中转"),
                              host: PlaybackDiagnostics.host(url), segmented: stream != nil,
                              memoryOnly: embyRelay, sourceBitrate: film.selectedSource?.bitrate)
        } else if detail == .sources, librarySession != nil {
            SourceChooser(film: film, current: film.selectedSource?.id, position: playback.position,
                          cancel: { panel = nil }) { selected in
                guard let source = selected.selectedSource else { return }
                panel = nil
                if terminal || !playback.ready {
                    playback.stop()
                    onSelect(selected, nil, mode, false)
                } else if source.id != film.sourceKey {
                    begin(source, preference: mode, choice: selected)
                }
            }
        } else if detail == .assistant, librarySession != nil {
            NavigationStack {
                BeachAssistant(film: film)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { panel = nil } } }
            }
        } else {
            speedOptions
        }
    }

    private var speedOptions: some View {
        NavigationStack {
            List {
                ForEach([Float(0.5), 0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { value in
                    Button {
                        playback.speed = value
                        rate = Double(value)
                        haptic += 1
                        panel = nil
                    } label: {
                        HStack {
                            Text("\(value.formatted())×")
                            Spacer()
                            if playback.speed == value { Image(systemName: "checkmark").foregroundStyle(Color.sea) }
                        }.contentShape(Rectangle())
                    }
                }
            }
            .navigationTitle("播放速度")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { panel = nil } }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

private struct VideoSurface: UIViewRepresentable {
    @ObservedObject var player: PlaybackEngine
    let size: CGSize

    final class VideoHostView: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            for child in subviews {
                if child.frame != bounds { child.frame = bounds }
                (child as? MPVSurface)?.updateDrawable()
            }
        }
    }

    func makeUIView(context: Context) -> VideoHostView {
        let view = VideoHostView()
        view.clipsToBounds = true
        player.vlc?.drawable = view
        return view
    }

    func updateUIView(_ view: VideoHostView, context: Context) {
        if player.kernel == .vlc {
            player.vlc?.drawable = view
            return
        }
        guard player.kernel == .mpv else { return }
        let video = player.mpv?.view
        for child in view.subviews where child !== video { child.removeFromSuperview() }
        if let video {
            if video.superview !== view {
                video.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                view.addSubview(video)
            }
            let target = view.bounds.width > 1 && view.bounds.height > 1 ? view.bounds : CGRect(origin: .zero, size: size)
            if video.frame != target { video.frame = target }
            (video as? MPVSurface)?.updateDrawable()
            if view.bounds.size != size {
                view.setNeedsLayout()
                Task { @MainActor [weak view, weak video] in
                    guard let view, let video, video.superview === view else { return }
                    if video.frame != view.bounds { video.frame = view.bounds }
                    (video as? MPVSurface)?.updateDrawable()
                }
            }
        }
    }
}

struct PlayerTrack: Identifiable {
    let id: Int32
    let name: String
}

@MainActor
final class Playback: NSObject, ObservableObject, VLCMediaPlayerDelegate {
    @Published private(set) var player = PlaybackEngine()
    @Published private(set) var playing = false
    @Published private(set) var advanced = false
    @Published private(set) var ready = false
    @Published private(set) var failed = false
    @Published private(set) var ended = false
    @Published private(set) var seekable = false
    @Published private(set) var duration: Double = 0
    @Published private(set) var videoSize: CGSize = .zero
    @Published private(set) var stalled = false
    @Published private(set) var traffic = PlaybackTraffic()
    @Published private(set) var firstFrameMS: Int?
    private var firstPicture = FirstPicture()
    @Published private(set) var bufferedEnd: Double = 0
    private var buffer = PlaybackBuffer()
    private var bufferMS = 0
    private var usesDisk = false
    private var sourceBitrate: Int?
    @Published private(set) var loadingStage = PlaybackLoading.Stage.connecting
    private(set) var startupTimedOut = false
    private var lastTime = Date()
    private var seekStarted: Date?
    private var staleSeekPositions: Set<Double> = []
    private let seekQueue = DispatchQueue(label: "app.beach.playback.seek", qos: .userInitiated)
    private var queuedSeek: DispatchWorkItem?
    private var pendingTeardowns = 0
    private var teardownWaiters: [@MainActor () -> Void] = []
    private var lastBytes: (input: Int32, demux: Int32) = (0, 0)
    @Published private(set) var position: Double = 0
    private var audioRecovery = AudioTrackRecovery()
    @Published private(set) var subtitles: [PlayerTrack] = []
    var subtitleIndex: Int32?
    var subtitleDelay = 0
    @Published var speed: Float = 1 { didSet { setRate(speed) } }
    // Zero is an explicit rewind. Only nil means there is no outstanding target.
    private var pendingResume: Double?
    var effectivePosition: Double { pendingResume ?? position }
    private var started = false
    private var isInbox = false
    private var lastSave = Date()
    private var progress: ((Double, Double, Bool, Double, Int, [Date: Double]) -> Void)?
    private var watch = WatchMeter()

    private var videoResume = VideoResume()
    private var suspendedVideoTrack: Int32?
    private var backgroundPolicy: Bool?

    var livePosition: Double {
        guard backgroundPolicy != false else { return position }
        let value = player.position
        return seekStarted == nil && value > 0 && !staleAfterRewind(value) ? value : position
    }

    private func staleAfterRewind(_ seconds: Double) -> Bool {
        // A zero landing can be followed by one last sample from before the seek.
        position == 0 && seekStarted == nil && seconds > 0 && staleSeekPositions.contains(seconds)
            && (!playing || Date().timeIntervalSince(lastTime) < 1.25)
    }

    private func sampleWatch(at seconds: Double, rate: Float? = nil) {
        // A pending seek exposes the requested position before the decoder gets there.
        guard playing, advanced, progress != nil, !ended, !failed, seekStarted == nil, pendingResume == nil else { return }
        watch.sample(position: seconds, rate: Double(rate ?? player.rate), uptime: ProcessInfo.processInfo.systemUptime)
    }

    func setRate(_ value: Float) {
        sampleWatch(at: livePosition, rate: value)
        player.rate = value
    }

    private func playbackChanged(_ active: Bool) {
        guard playing != active else { return }
        if active {
            if seekStarted != nil { seekStarted = Date() }
            playing = true
            sampleWatch(at: livePosition)
        } else {
            position = livePosition
            sampleWatch(at: position, rate: 0)
            playing = false
            save()
        }
    }

    @MainActor func adopt(_ request: SourceTransfer, cacheMS: Int) {
        cancelQueuedSeek()
        subtitles = []
        player.stop()
        trackTeardown(of: player)
        player = request.player
        firstPicture = request.firstPicture
        firstFrameMS = firstPicture.milliseconds
        advanced = true
        audioRecovery = AudioTrackRecovery()
        watch = WatchMeter()
        seekStarted = nil
        staleSeekPositions.removeAll()
        pendingResume = nil
        position = request.target
        duration = player.duration
        if duration <= 0 { duration = request.source.duration ?? 0 }
        seekable = duration > 0 && player.isSeekable
        lastSave = Date()
        lastTime = lastSave
        traffic.reset()
        usesDisk = request.stream != nil
        bufferMS = cacheMS
        sourceBitrate = request.source.bitrate
        lastBytes = (0, 0)
        resetBuffer()
        videoSize = player.videoSize
        stalled = false
        playing = request.wasPlaying
        failed = false
        ended = false
        ready = true
        started = true
        observeEngine()
        setRate(speed)
        request.restoreAudio()
        updateSubtitles()
    }

    func start(_ url: URL, direct: Bool, at start: Double, pendingStart: Double? = nil, cacheMS: Int,
               bitrate: Int?, disk: Bool, userAgent: String? = nil, inbox: Bool = false,
               progress: @escaping (Double, Double, Bool, Double, Int, [Date: Double]) -> Void) {
        guard self.progress == nil else { return }
        self.progress = progress
        isInbox = inbox
        usesDisk = disk
        traffic.reset()
        bufferMS = cacheMS
        sourceBitrate = bitrate
        buffer.reset(at: 0, cacheMS: cacheMS, bitrate: bitrate)
        loadingStage = .connecting
        pendingResume = pendingStart ?? (start > 0 ? start : nil)
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playback, mode: .moviePlayback)
        try? audio.setPreferredIOBufferDuration(0.015)
        try? audio.setActive(true)
        player.open(url, direct: direct, cacheMS: cacheMS, muted: false, userAgent: userAgent)
        observeEngine()
        firstPicture.start(at: ProcessInfo.processInfo.systemUptime)
        firstFrameMS = nil
        player.start()
        sampleTraffic()
    }

    private func observeEngine() {
        player.vlc?.delegate = self
        player.mpv?.onChange = { [weak self] in
            self?.syncMPV()
            self?.updateSubtitles()
        }
    }

    private func syncMPV() {
        guard progress != nil, !failed, !ended, let mpv = player.mpv else { return }
        if mpv.failed || mpv.ended {
            finishPlayback(completed: mpv.ended && advanced)
            return
        }
        guard mpv.ready else { return }
        if !ready {
            ready = true
            lastTime = Date()
            started = true
            player.rate = speed
            updateSubtitles()
            if let backgroundPolicy {
                playing = mpv.playing
                background(continueAudio: backgroundPolicy)
            }
        }
        playbackChanged(mpv.playing)
    }

    func tickMPV() {
        guard player.mpv != nil else { return }
        syncMPV()
        guard ready, !failed, !ended, progress != nil else { return }
        recordFirstPicture()
        let time = player.position
        if time != position || duration == 0 || pendingResume != nil || seekStarted != nil {
            updateTime(time)
        }
    }

    func sampleTraffic(downloaded: Int64? = nil) {
        guard progress != nil, !ended, !failed else { return }
        if usesDisk && downloaded == nil { return }
        let stats = player.vlc?.media?.statistics
        if let stats { lastBytes = (stats.readBytes, stats.demuxReadBytes) }
        let bytes = downloaded.map { Int32(truncatingIfNeeded: $0) } ?? player.mpv?.bytes ?? stats?.readBytes
        if let mpv = player.mpv, ready, seekStarted == nil { bufferedEnd = mpv.bufferedEnd }
        traffic.sample(bytes: bytes, uptime: ProcessInfo.processInfo.systemUptime)
        if let stats, ready, seekStarted == nil {
            buffer.sample(input: stats.readBytes, demux: stats.demuxReadBytes, position: position, duration: duration)
            if bufferedEnd != buffer.end { bufferedEnd = buffer.end }
        }
        if !ready && traffic.hasData && loadingStage != .receiving {
            loadingStage = .receiving
        }
    }

    private func resetBuffer() {
        buffer.reset(at: position, cacheMS: bufferMS, bitrate: sourceBitrate,
                     input: lastBytes.input, demux: lastBytes.demux)
        bufferedEnd = 0
    }

    // Each engine also waits for its earlier route attempts. Keep discarded
    // engines in the same handoff as the one still attached to the surface.
    func trackTeardown(of engine: PlaybackEngine) {
        pendingTeardowns += 1
        engine.whenStopped { [self] in
            pendingTeardowns -= 1
            guard pendingTeardowns == 0 else { return }
            let waiters = teardownWaiters
            teardownWaiters.removeAll()
            waiters.forEach { $0() }
        }
    }

    func stop(completion: (@MainActor () -> Void)? = nil) {
        defer {
            if let completion {
                teardownWaiters.append(completion)
                trackTeardown(of: player)
            }
        }
        guard progress != nil else { return }
        cancelQueuedSeek()
        if !ended && !failed {
            position = livePosition
            sampleWatch(at: position, rate: 0)
            save()
        }
        progress = nil
        subtitles = []
        if !isInbox {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        player.stop()
    }

    var hasPicture: Bool { player.displayed > 0 }

    func recordFirstPicture() {
        guard firstFrameMS == nil, progress != nil, !ended, !failed else { return }
        firstPicture.sample(displayed: player.displayed, at: ProcessInfo.processInfo.systemUptime)
        if let ms = firstPicture.milliseconds { firstFrameMS = ms }
    }

    func checkStartup(requirePicture: Bool = false) {
        guard progress != nil, !failed, !ended,
              !ready || (requirePicture && (!hasPicture || !advanced)) else { return }
        startupTimedOut = true
        failed = true
        ready = false
        playing = false
        stop()
    }

    func checkPlayback() {
        guard progress != nil, ready else { return }
        let gap = Date().timeIntervalSince(lastTime)
        let waiting = playing && gap > 1.4
        if stalled != waiting { stalled = waiting }
        guard seekStarted == nil else { return }
        let size = player.videoSize
        if size.width > 0, size.height > 0, size != videoSize { videoSize = size }
        guard playing, !stalled, player.isPlaying, let player = player.vlc else { return }
        if let track = audioRecovery.replacement(current: player.currentAudioTrackIndex,
                                                 indexes: player.audioTrackIndexes,
                                                 uptime: ProcessInfo.processInfo.systemUptime) {
            player.currentAudioTrackIndex = track
        }
    }

    func toggle() {
        if playing { pause() } else { player.play() }
        syncMPV()
    }

    func pause() {
        position = livePosition
        sampleWatch(at: position, rate: 0)
        if playing { player.pause(); syncMPV() }
        save()
    }

    func background(continueAudio: Bool) {
        if !continueAudio { cancelQueuedSeek() }
        traffic.sample(bytes: nil, uptime: ProcessInfo.processInfo.systemUptime)
        let entryPosition = livePosition
        videoResume.enter(audio: continueAudio, playing: playing, position: entryPosition)
        position = entryPosition
        backgroundPolicy = continueAudio
        player.mpv?.background()
        if continueAudio {
            sampleWatch(at: entryPosition)
            let track = player.vlc?.currentVideoTrackIndex ?? -1
            if track >= 0 {
                suspendedVideoTrack = track
                player.vlc?.currentVideoTrackIndex = -1
            }
            save()
        } else if playing || watch.seeks > 0 {
            pause()
        }
    }

    func foreground(resume: Bool) {
        // A lock-screen seek while suspended supersedes the entry position.
        let pending = backgroundPolicy == false && seekStarted != nil ? position : nil
        backgroundPolicy = nil
        player.mpv?.foreground()
        guard let recovery = videoResume.leave(position: livePosition, resume: resume),
              !ended, !failed else { return }
        if let track = suspendedVideoTrack {
            player.vlc?.currentVideoTrackIndex = track
            suspendedVideoTrack = nil
        }
        // Re-prime the decoder from a seek point after video output was suspended.
        let target = pendingResume ?? pending ?? recovery.target
        if ready, seekable, target >= 0, target < duration {
            seek(target, manual: false, precise: true)
        }
        if recovery.play { player.play() }
    }

    private func cancelQueuedSeek() {
        player.mpv?.cancelPendingSeek()
        queuedSeek?.cancel()
        queuedSeek = nil
    }

    func seek(_ seconds: Double, manual: Bool = true, precise: Bool = false) {
        guard progress != nil, !ended, !failed, seekable, seconds.isFinite, duration.isFinite, duration > 0 else { return }
        guard !isInbox || ready else { return }
        guard manual || seconds > 0 || (isInbox && pendingResume == 0) || position == 0 else { return }
        sampleWatch(at: livePosition)
        watch.interrupt(seek: manual)
        // Both engines can repeat the old time or finish a superseded short seek.
        if seekStarted != nil {
            // VLCTime truncates precise targets to whole milliseconds.
            let prior = player.vlc == nil ? position : (position * 1000).rounded(.down) / 1000
            staleSeekPositions.insert(prior)
        }
        staleSeekPositions.insert(player.position)
        position = min(duration, max(0, seconds))
        resetBuffer()
        seekStarted = Date()
        lastTime = Date()
        pendingResume = isInbox ? position : nil
        if let mpv = player.mpv { mpv.seek(position); return }
        guard let player = player.vlc else { return }
        cancelQueuedSeek()
        let exact = precise || UserDefaults.standard.bool(forKey: "beach.play.precise")
        // Only the libVLC seek runs off-main. Supersede any unstarted seek,
        // and never look up a different player after a source transfer.
        let work = DispatchWorkItem { [player, position, duration] in
            if exact {
                player.time = VLCTime(int: Int32(min(position * 1000, Double(Int32.max))))
            } else { player.position = Float(position / duration) }
        }
        queuedSeek = work
        if isInbox {
            work.notify(queue: .main) { [weak self, weak work] in
                guard let self, self.queuedSeek === work else { return }
                self.queuedSeek = nil
            }
        }
        seekQueue.async(execute: work)
    }

    private func save() {
        guard !ended, !failed, duration > 0, pendingResume == nil else { return }
        guard position > 0 || (position == 0 && watch.seeks > 0) else { return }
        guard let (watched, seeks, hours) = watch.drain(at: position) else { return }
        progress?(position, duration, false, watched, seeks, hours)
        lastSave = Date()
    }

    func mediaPlayerTimeChanged(_ notification: Notification) {
        guard player.vlc != nil, !failed, !ended else { return }
        recordFirstPicture()
        updateTime(player.position)
    }

    private func updateTime(_ seconds: Double) {
        // The suspended decoder can repeat its pre-seek time even after landing.
        guard backgroundPolicy != false else { return }
        // Only a deliberate seek can take an existing position back to zero.
        // A decoder reset must not count as a landing near the start.
        guard seconds > 0 || (seconds == 0 && position == 0) else { return }
        guard !staleAfterRewind(seconds) else { return }
        if let seekStarted {
            if let target = pendingResume {
                // No timeout can turn a pre-seek sample into a successful Inbox resume.
                if let mpv = player.mpv {
                    guard mpv.seekSettled else { return }
                } else {
                    guard queuedSeek == nil, abs(seconds - target) <= (target == 0 ? 0.5 : 2) else { return }
                }
            }
            if seconds != position {
                let recent = Date().timeIntervalSince(seekStarted) < 1.25
                // Waiting for a source transfer can leave the old engine paused
                // on its exact pre-seek time for much longer than the timeout.
                if staleSeekPositions.contains(seconds) && (!playing || recent) { return }
                if recent && abs(position - seconds) > 2 { return }
            }
            self.seekStarted = nil
            pendingResume = nil
        }
        if seconds > 0 && !staleSeekPositions.isEmpty { staleSeekPositions.removeAll() }
        lastTime = Date()
        if stalled { stalled = false }
        let length = player.duration
        if length > 0, length != duration { duration = length }
        if seekable != (duration > 0 && player.isSeekable) {
            seekable = duration > 0 && player.isSeekable
        }
        if let resume = pendingResume, ready, seekable {
            if resume < duration {
                seek(resume, manual: false)
                return
            }
            // A refreshed stream may report a short provisional duration.
            if !isInbox { pendingResume = nil }
        }
        position = seconds
        if !advanced && playing && seconds > 0 && hasPicture { advanced = true }
        sampleWatch(at: seconds)
        if Date().timeIntervalSince(lastSave) >= 5 { save() }
    }

    func mediaPlayerStateChanged(_ notification: Notification) {
        guard let player = player.vlc, !failed, !ended else { return }
        switch player.state {
        case .buffering:
            if !ready && !traffic.hasData { loadingStage = .buffering }
        case .playing:
            sampleTraffic()
            ready = true
            lastTime = Date()
            if !started {
                started = true
                player.rate = speed
            }
            playbackChanged(true)
            updateSubtitles()
            if let backgroundPolicy { background(continueAudio: backgroundPolicy) }
        case .paused:
            playbackChanged(false)
        case .ended where ready && advanced && (duration == 0 || position >= duration - 3):
            finishPlayback(completed: true)
        case .error, .stopped, .ended:
            finishPlayback(completed: false)
        default:
            if ready && subtitles.count != Int(player.numberOfSubtitlesTracks) {
                updateSubtitles()
            }
        }
    }

    private func finishPlayback(completed: Bool) {
        cancelQueuedSeek()
        sampleWatch(at: livePosition, rate: 0)
        if completed && !(isInbox && pendingResume != nil) {
            ended = true
            playing = false
            ready = false
            if duration > 0 { position = duration }
            if let (watched, seeks, hours) = watch.drain() {
                progress?(duration, duration, true, watched, seeks, hours)
            }
        } else {
            position = livePosition
            save()
            failed = true
            playing = false
            ready = false
        }
    }

    func applySubtitles() {
        guard ready else { return }
        player.mpv?.subtitles(id: subtitleIndex, delay: subtitleDelay)
        guard let player = player.vlc else { return }
        if let subtitleIndex, player.currentVideoSubTitleIndex != subtitleIndex {
            player.currentVideoSubTitleIndex = subtitleIndex
        }
        player.currentVideoSubTitleDelay = numericCast(subtitleDelay * 100_000)
    }

    private func updateSubtitles() {
        if let mpv = player.mpv {
            subtitles = mpv.state.subtitles.map { PlayerTrack(id: $0.id, name: $0.name) }
            applySubtitles()
            return
        }
        guard let player = player.vlc else { return }
        subtitles = zip(player.videoSubTitlesIndexes, player.videoSubTitlesNames).compactMap { index, label in
            guard let id = index as? NSNumber, let text = label as? String else { return nil }
            return PlayerTrack(id: id.int32Value, name: id.int32Value == -1 ? "关闭" : text)
        }
        applySubtitles()
    }
}
