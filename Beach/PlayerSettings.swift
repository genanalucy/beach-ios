import SwiftUI


struct PlayerSettings: View {
    @AppStorage(PlaybackKernel.key) private var kernel = PlaybackKernel.mpv
    @Environment(BeachSession.self) private var session
    @AppStorage(FrameTimeline.enabledKey) private var fullTimeline = FrameTimeline.enabledByDefault
    @AppStorage(FrameTimeline.intervalKey) private var frameInterval = FrameTimeline.defaultInterval
    @AppStorage(VideoPreferences.playbackModeKey) private var mode = VideoPreferences.playbackMode()

    var body: some View {
        Form {
            Section {
                Picker("播放内核", selection: $kernel) {
                    ForEach(PlaybackKernel.allCases, id: \.self) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                if kernel == .mpv {
                    NavigationLink { MPVQualitySettings() } label: {
                        Label("MPV 画质与补帧", systemImage: "slider.horizontal.3")
                    }
                }
            } header: {
                Text("播放内核")
            } footer: {
                Text("下次打开视频时生效。")
            }
            if session.client.emby != nil {
                Section("默认播放方式") {
                    Picker("默认播放方式", selection: $mode) {
                        Text("自动").tag(EmbyPlaybackMode.automatic)
                        Text("视频直连").tag(EmbyPlaybackMode.direct)
                        Text("Emby 中转").tag(EmbyPlaybackMode.relay)
                    }
                    .pickerStyle(.segmented)
                }
            }
            Section {
                Toggle("全片缩略图", isOn: $fullTimeline)
                Picker("缩略图间隔", selection: Binding(
                    get: { FrameTimeline.validatedInterval(frameInterval) },
                    set: { frameInterval = $0 }
                )) {
                    ForEach(FrameTimeline.intervals, id: \.self) { seconds in
                        Text(seconds == 30 ? "30 秒" : "\(seconds / 60) 分钟").tag(seconds)
                    }
                }
                .pickerStyle(.menu)
            } footer: {
                Text("浏览全片画面会额外读取视频。频繁读取网盘文件可能触发限流。")
            }
            Section {
                NavigationLink { PlaybackSettings() } label: {
                    Label("播放设置", systemImage: "play.circle.fill")
                }
                NavigationLink { SourceSettings() } label: {
                    Label("默认片源", systemImage: "rectangle.stack")
                }
                NavigationLink { GestureSettings() } label: {
                    Label("播放手势", systemImage: "hand.tap.fill")
                }
                NavigationLink { AppearanceSettings() } label: {
                    Label("界面偏好", systemImage: "slider.horizontal.3")
                }
            }
        }
        .beachBackground(grouped: true)
        .navigationTitle("播放器设置")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SourceSettings: View {
    @AppStorage(BeachSource.policyKey) private var policy: BeachSource.Policy = .library
    @AppStorage(BeachSource.rememberKey) private var remember = true

    var body: some View {
        Form {
            Toggle("记住上次成功播放的片源", isOn: $remember)
                .disabled(policy == .ask)
            Section("选源规则") {
                ForEach(BeachSource.Policy.allCases, id: \.self) { choice in
                    Button { policy = choice } label: {
                        HStack {
                            Text(choice.label).foregroundStyle(.primary)
                            Spacer()
                            if policy == choice { Image(systemName: "checkmark").foregroundStyle(Color.beachAccent) }
                        }.contentShape(Rectangle())
                    }.accessibilityAddTraits(policy == choice ? .isSelected : [])
                }
            }
        }
        .beachBackground(grouped: true)
        .navigationTitle("默认片源").navigationBarTitleDisplayMode(.inline)
    }
}

private struct PlaybackSettings: View {
    @Environment(BeachSession.self) private var session
    @AppStorage(VideoPreferences.playbackModeKey) private var mode = VideoPreferences.playbackMode()
    @AppStorage(VideoPreferences.enabledKey) private var enabled = true
    @AppStorage(VideoPreferences.wifiKey) private var wifi = VideoPreferences.wifiDefault
    @AppStorage(VideoPreferences.cellularKey) private var cellular = VideoPreferences.cellularDefault
    @AppStorage(VideoPreferences.detailModeKey) private var detailMode = VideoPreferences.DetailMode.always
    @AppStorage(VideoPreferences.prepareKey) private var prepare = true
    @AppStorage("beach.play.resume") private var resume = true
    @AppStorage(SubtitleSession.enabledKey) private var autoSubtitles = true
    @AppStorage("beach.play.backgroundAudio") private var audio = false
    @AppStorage("beach.play.resumeForeground") private var foreground = true
    @AppStorage("beach.play.idleAfterPause") private var idle = true
    @AppStorage("beach.play.precise") private var precise = false
    @AppStorage(PlaybackDecoder.compatibilityKey) private var compatibility = false
    @AppStorage("beach.play.backward") private var backward = 10
    @AppStorage("beach.play.forward") private var forward = 10
    @AppStorage("beach.play.cacheMS") private var buffer = 1000
    @AppStorage("player.rate") private var rate = 1.0

    private var detail: Binding<VideoPreferences.DetailMode> {
        Binding(get: { prepare ? detailMode : .never }, set: { mode in
            detailMode = mode
            prepare = mode != .never
        })
    }

    private var relay: Bool { session.client.emby != nil && mode == .relay }

    var body: some View {
        Form {
            Section {
                Toggle("预缓冲到本地文件", isOn: $enabled)
                limit("Wi-Fi 缓冲上限", selection: $wifi)
                limit("蜂窝网络缓冲上限", selection: $cellular, allowOff: true)
            } footer: {
                Text("退出播放或切到后台仍保留缓存。另一部影片出画后清理上一部。缓冲上限仅限制前方预读量，反复跳转可能消耗更多流量。")
            }
            Section {
                Picker("进入详情后预加载", selection: detail) {
                    Text("始终开启").tag(VideoPreferences.DetailMode.always)
                    Text("仅 Wi-Fi").tag(VideoPreferences.DetailMode.wifi)
                    Text("关闭").tag(VideoPreferences.DetailMode.never)
                }
                PreloadLibraries(namespace: session.videoNamespace)
                    .disabled(detail.wrappedValue == .never)
            } footer: {
                Text(relay ? "默认使用 Emby 中转时，暂停详情页直链预加载。" : "进入详情页后先获取当前片源的直链。开启本地预缓冲后，支持分段读取的片源还会预载少量视频数据。")
            }
            .disabled(relay)
            Section("播放习惯") {
                Toggle("继续上次进度播放", isOn: $resume)
                Toggle("切到后台继续播放音频", isOn: $audio)
                Toggle("回到前台自动播放", isOn: $foreground).disabled(audio)
                Toggle("暂停后允许自动锁屏", isOn: $idle)
            }
            Section {
                Toggle("自动匹配迅雷字幕", isOn: $autoSubtitles)
            } footer: {
                Text("开启后，播放时会向迅雷发送影片编号或片名。更改从下次播放开始生效。")
            }
            Section {
                NavigationLink("系统媒体控制") { PlayerRemoteSettings() }
                Picker("播放速度", selection: $rate) {
                    ForEach([0.5, 0.75, 1, 1.25, 1.5, 1.75, 2], id: \.self) { speed in
                        Text("\(speed.formatted())×").tag(speed)
                    }
                }
            }
            Section {
                Toggle("兼容解码", isOn: $compatibility)
            } footer: {
                Text("下次打开或切换片源时使用软件解码。高分辨率视频可能更耗电或卡顿。")
            }
            Section("进度") {
                Toggle("精准定位进度", isOn: $precise)
                seconds("快退时间", selection: $backward)
                seconds("快进时间", selection: $forward)
            }
            Section("播放器缓冲") {
                Picker("播放缓冲时间", selection: $buffer) {
                    ForEach([300, 500, 1000, 1500, 2000, 3000, 5000], id: \.self) { value in
                        Text("\((Double(value) / 1000).formatted()) 秒").tag(value)
                    }
                }
            }
        }
        .environment(\.defaultMinListRowHeight, 54)
        .toggleStyle(SwitchToggleStyle(tint: Color(uiColor: .systemGreen)))
        .modifier(PlaybackBackground())
        .navigationTitle("播放").navigationBarTitleDisplayMode(.inline)
    }

    private func limit(_ title: String, selection: Binding<Int>, allowOff: Bool = false) -> some View {
        Picker(title, selection: selection) {
            if allowOff { Text("关闭").tag(0) }
            ForEach(VideoPreferences.limits, id: \.self) { value in
                Text(value >= 1024 ? "\(value / 1024) GB" : "\(value) MB").tag(value)
            }
        }
        .disabled(!enabled)
    }

    private func seconds(_ title: String, selection: Binding<Int>) -> some View {
        Picker(title, selection: selection) {
            ForEach([5, 10, 15, 20, 30, 45, 60, 90, 120, 180], id: \.self) { value in
                Text("\(value) 秒").tag(value)
            }
        }
    }
}

private struct PlaybackBackground: ViewModifier {
    @AppStorage("beach.appearance.background") private var style: BeachBackgroundStyle = .bay
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if style == .bay && scheme == .light && !reduceTransparency {
            content.scrollContentBackground(.hidden)
                .background {
                    LinearGradient(colors: [Color(red: 0.90, green: 0.89, blue: 0.94),
                                            Color(red: 0.98, green: 0.95, blue: 0.96)],
                                   startPoint: .top, endPoint: .bottom).ignoresSafeArea()
                }
        } else {
            content.beachBackground(grouped: true)
        }
    }
}

private struct PreloadLibraries: View {
    @Environment(BeachSession.self) private var session
    @AppStorage private var data: Data
    @State private var libraries: [DiscoverOption]?

    init(namespace: String) {
        _data = AppStorage(wrappedValue: Data(), VideoPreferences.librariesKey(namespace: namespace))
    }

    private var selection: Set<String> {
        VideoPreferences.libraryIDs(data) ?? Set((libraries ?? []).map(\.key))
    }

    var body: some View {
        NavigationLink {
            List {
                if let libraries, !libraries.isEmpty {
                    Button {
                        data = Data()
                    } label: {
                        row("全部已选资源库", checked: data.isEmpty)
                    }
                    Section {
                        ForEach(libraries) { library in
                            Button {
                                var ids = selection
                                if !ids.insert(library.key).inserted { ids.remove(library.key) }
                                if let updated = try? JSONEncoder().encode(ids) { data = updated }
                            } label: {
                                row(library.name, checked: selection.contains(library.key))
                            }
                        }
                    }
                } else {
                    ContentUnavailableView("暂无已选资源库", systemImage: "rectangle.stack")
                }
            }
            .modifier(PlaybackBackground())
            .navigationTitle("适用资源库").navigationBarTitleDisplayMode(.inline)
        } label: {
            LabeledContent("适用资源库") {
                if let libraries {
                    let chosen = selection
                    Text(libraries.filter { chosen.contains($0.key) }.count.formatted())
                } else {
                    ProgressView()
                }
            }
        }
        .task {
            if let store = session.client.emby {
                libraries = await store.selectedLibraries().map { DiscoverOption(key: $0.id, name: $0.name) }
            } else {
                libraries = [DiscoverOption(key: VideoPreferences.legacyLibrary, name: "Beach 资料库")]
            }
        }
    }

    private func row(_ label: String, checked: Bool) -> some View {
        HStack {
            Text(label).foregroundStyle(.primary)
            Spacer()
            if checked { Image(systemName: "checkmark").foregroundStyle(Color.beachAccent) }
        }
        .contentShape(Rectangle())
        .accessibilityAddTraits(checked ? .isSelected : [])
    }
}

private struct AppearanceSettings: View {
    @AppStorage("beach.ui.brightness") private var brightness = true
    @AppStorage("beach.ui.hide") private var hide = 3
    @AppStorage("beach.ui.remaining") private var remaining = false
    @AppStorage("beach.ui.entry") private var entry = "landscape"
    @AppStorage("beach.ui.jumpHint") private var jumpHint = true
    @AppStorage("beach.ui.title") private var title = true
    @AppStorage("beach.ui.preview") private var preview = true

    var body: some View {
        Form {
            Section {
                NavigationLink("OSD 信息显示") { PlayerOSDSettings() }
                NavigationLink("自定义播放器按钮") { PlayerButtonSettings() }
            }
            Section("亮度") { Toggle("播放器独立亮度", isOn: $brightness) }
            Section("控制栏") {
                Picker("进度条时间模式", selection: $remaining) {
                    Text("总时长").tag(false)
                    Text("剩余时长").tag(true)
                }
                Picker("自动隐藏", selection: $hide) {
                    ForEach([2, 3, 5, 8, 10, 15], id: \.self) { value in Text("\(value) 秒").tag(value) }
                    Text("从不").tag(0)
                }
            }
            Section("屏幕方向") {
                Picker("进入播放器时", selection: $entry) {
                    Text("跟随系统").tag("auto")
                    Text("强制横屏").tag("landscape")
                    Text("强制竖屏").tag("portrait")
                }
            }
            Section("提示信息") {
                Toggle("显示影片标题", isOn: $title)
                Toggle("快进快退提示", isOn: $jumpHint)
                Toggle("拖动时预览画面和时间", isOn: $preview)
            }
        }
        .beachBackground(grouped: true)
        .navigationTitle("界面偏好").navigationBarTitleDisplayMode(.inline)
    }
}

private struct PlayerButtonSettings: View {
    @AppStorage("beach.button.skip") private var skip = true
    @AppStorage("beach.button.play") private var play = true
    @AppStorage("beach.button.scale") private var scale = true
    @AppStorage("beach.button.rotate") private var rotate = true
    @AppStorage("beach.button.speed") private var speed = true
    @AppStorage("beach.button.tracks") private var subtitles = true
    @AppStorage("beach.button.lock") private var lock = true

    var body: some View {
        Form {
            Toggle("快退快进按钮", isOn: $skip)
            Toggle("播放暂停按钮", isOn: $play)
            Toggle("画面缩放按钮", isOn: $scale)
            Toggle("旋屏按钮", isOn: $rotate)
            Toggle("速度调节按钮", isOn: $speed)
            Toggle("字幕按钮", isOn: $subtitles)
            Toggle("屏幕锁定按钮", isOn: $lock)
        }
        .beachBackground(grouped: true)
        .navigationTitle("自定义播放器按钮")
        .navigationBarTitleDisplayMode(.inline)
    }
}
