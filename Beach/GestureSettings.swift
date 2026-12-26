import SwiftUI

enum TapAction: String, CaseIterable {
    case controls, toggle, seek, speed, none

    var label: String {
        switch self {
        case .controls: return "显示或隐藏控制栏"
        case .toggle: return "播放或暂停"
        case .seek: return "快退或快进"
        case .speed: return "切换倍速"
        case .none: return "无操作"
        }
    }
}

struct GesturePreferences: DynamicProperty {
    @AppStorage("beach.gesture.pinch") var pinch = true
    @AppStorage("beach.gesture.rememberZoom") var rememberZoom = true
    @AppStorage("beach.gesture.move") var move = true
    @AppStorage("beach.gesture.reset") var reset = true
    @AppStorage("beach.gesture.horizontal") var horizontal = true
    @AppStorage("beach.gesture.swipeSensitivity") var swipeSensitivity = PlaybackGeometry.defaultSwipeSensitivity
    @AppStorage("beach.gesture.brightness") var brightness = true
    @AppStorage("beach.gesture.volume") var volume = true
    @AppStorage("beach.gesture.holdExit") var holdExit = false
    @AppStorage("beach.gesture.leftRate") var leftRate = 2.0
    @AppStorage("beach.gesture.rightRate") var rightRate = 2.0
    @AppStorage("beach.gesture.singleCenter") var singleCenter = TapAction.controls
    @AppStorage("beach.gesture.singleEdges") var singleEdges = TapAction.controls
    @AppStorage("beach.gesture.doubleCenter") var doubleCenter = TapAction.toggle
    @AppStorage("beach.gesture.doubleEdges") var doubleEdges = TapAction.seek
    @AppStorage("beach.gesture.doubleHaptic") var doubleHaptic = true
    @AppStorage("beach.gesture.holdHaptic") var holdHaptic = true
    @AppStorage("beach.gesture.panHaptic") var panHaptic = false
    @AppStorage("beach.gesture.timelineHaptic") var timelineHaptic = true
}

struct GestureSettings: View {
    private var preferences = GesturePreferences()
    @State private var showControlsWarning = false

    var body: some View {
        Form {
            Section {
                Toggle("双指缩放画面", isOn: preferences.$pinch)
                Toggle("记住缩放大小", isOn: preferences.$rememberZoom)
                Toggle("双指移动画面", isOn: preferences.$move)
                Toggle("双指单击重置画面", isOn: preferences.$reset)
            }
            Section {
                Toggle("水平滑动调节进度", isOn: preferences.$horizontal)
                if preferences.horizontal {
                    VStack(spacing: 6) {
                        HStack {
                            Text("左右滑动灵敏度")
                            Spacer()
                            Text("\(preferences.swipeSensitivity.formatted())×")
                                .monospacedDigit().foregroundStyle(Color.beachAccent)
                            Button("恢复默认灵敏度", systemImage: "arrow.counterclockwise") {
                                preferences.swipeSensitivity = PlaybackGeometry.defaultSwipeSensitivity
                            }
                            .labelStyle(.iconOnly).buttonStyle(.borderless)
                            .disabled(preferences.swipeSensitivity == PlaybackGeometry.defaultSwipeSensitivity)
                        }
                        Slider(value: preferences.$swipeSensitivity,
                               in: PlaybackGeometry.swipeSensitivityRange, step: 0.25) {
                            Text("左右滑动灵敏度")
                        } minimumValueLabel: {
                            Text("\(PlaybackGeometry.swipeSensitivityRange.lowerBound.formatted())×")
                        } maximumValueLabel: {
                            Text("\(PlaybackGeometry.swipeSensitivityRange.upperBound.formatted())×")
                        }
                        .accessibilityValue("\(preferences.swipeSensitivity.formatted()) 倍")
                    }
                    .padding(.vertical, 4)
                }
                Toggle("左侧垂直滑动调节亮度", isOn: preferences.$brightness)
                Toggle("右侧垂直滑动调节音量", isOn: preferences.$volume)
            }
            Section {
                Toggle("长按播放暂停键退出播放器", isOn: preferences.$holdExit)
            }
            Section("长按与点按倍速") {
                ratePicker("屏幕左侧", selection: preferences.$leftRate)
                ratePicker("屏幕右侧", selection: preferences.$rightRate)
            }
            Section("单击手势") {
                actionPicker("单击屏幕中间", selection: preferences.$singleCenter)
                actionPicker("单击屏幕两侧", selection: preferences.$singleEdges, edges: true)
            }
            Section("双击手势") {
                actionPicker("双击屏幕中间", selection: preferences.$doubleCenter)
                actionPicker("双击屏幕两侧", selection: preferences.$doubleEdges, edges: true)
            }
            Section("振动反馈") {
                Toggle("双击屏幕", isOn: preferences.$doubleHaptic)
                Toggle("长按屏幕", isOn: preferences.$holdHaptic)
                Toggle("滑动调节进度", isOn: preferences.$panHaptic)
                Toggle("拖动进度条", isOn: preferences.$timelineHaptic)
            }
        }
        .beachBackground(grouped: true)
        .navigationTitle("播放手势")
        .navigationBarTitleDisplayMode(.inline)
        .alert("请至少保留一个显示控制栏的手势", isPresented: $showControlsWarning) {
            Button("好", role: .cancel) {}
        }
    }

    private func ratePicker(_ title: String, selection: Binding<Double>) -> some View {
        Picker(title, selection: selection) {
            ForEach(2...16, id: \.self) { step in
                let rate = Double(step) / 4
                Text("\(rate.formatted())×").tag(rate)
            }
        }
        .pickerStyle(.menu)
    }

    private func actionPicker(_ title: String, selection: Binding<TapAction>, edges: Bool = false) -> some View {
        let guarded = Binding<TapAction>(get: { selection.wrappedValue }, set: { value in
            let choices = [preferences.singleCenter, preferences.singleEdges,
                           preferences.doubleCenter, preferences.doubleEdges]
            if selection.wrappedValue == .controls && value != .controls &&
                choices.filter({ $0 == .controls }).count == 1 {
                showControlsWarning = true
                return
            }
            selection.wrappedValue = value
        })
        return Picker(title, selection: guarded) {
            ForEach(TapAction.allCases, id: \.self) { action in
                if edges || (action != .seek && action != .speed) {
                    Text(action.label).tag(action)
                }
            }
        }
        .pickerStyle(.menu)
    }
}
