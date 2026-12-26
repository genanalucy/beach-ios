import Darwin
import SwiftUI
import UIKit

private struct OSDOptions: DynamicProperty {
    @AppStorage("beach.osd.clock") var clock = false
    @AppStorage("beach.osd.fps") var fps = false
    @AppStorage("beach.osd.network") var network = true
    @AppStorage("beach.osd.startup") var startup = true
    @AppStorage("beach.osd.speed") var speed = false
    @AppStorage("beach.osd.time") var time = false
    @AppStorage("beach.osd.cpu") var cpu = false
    @AppStorage("beach.osd.battery") var battery = false
    @AppStorage("beach.osd.background") var background = true
    @AppStorage("beach.osd.size") var size = 13
    @AppStorage("beach.osd.landscapeOnly") var landscapeOnly = false

    var enabled: Bool { clock || fps || network || speed || time || cpu || battery }
}

struct PlayerOSDSettings: View {
    private var options = OSDOptions()

    var body: some View {
        List {
            Section("播放状态") {
                Toggle("打开视频时显示加载日志", isOn: options.$startup)
                Toggle("播放网速", isOn: options.$network)
            }
            Section("OSD") {
                Toggle("系统时间", isOn: options.$clock)
                Toggle("实时帧率", isOn: options.$fps)
                Toggle("播放速度", isOn: options.$speed)
                Toggle("播放时间", isOn: options.$time)
                Toggle("应用 CPU 占用", isOn: options.$cpu)
                Toggle("设备电量", isOn: options.$battery)
            }
            Section("高级设置") {
                Toggle("文字背景", isOn: options.$background)
                Picker("文字大小", selection: options.$size) {
                    Text("小").tag(11)
                    Text("标准").tag(13)
                    Text("大").tag(16)
                    Text("特大").tag(19)
                }
                Toggle("仅横屏显示", isOn: options.$landscapeOnly)
            }
        }
        .listStyle(.insetGrouped)
        .beachBackground(grouped: true)
        .navigationTitle("OSD 信息显示")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct PlayerOSD: View {
    let player: PlaybackEngine
    let playing: Bool
    let speed: Float
    let position: Double
    let duration: Double
    let landscape: Bool
    let rateText: String?

    private var options = OSDOptions()
    @State private var readings = Readings()
    @Environment(\.scenePhase) private var phase

    init(player: PlaybackEngine, playing: Bool, speed: Float, position: Double, duration: Double,
         landscape: Bool, rateText: String?) {
        self.player = player
        self.playing = playing
        self.speed = speed
        self.position = position
        self.duration = duration
        self.landscape = landscape
        self.rateText = rateText
    }

    var body: some View {
        if options.enabled && (!options.landscapeOnly || landscape) && phase == .active {
            Text(verbatim: labels.joined(separator: "   "))
                .font(.system(size: CGFloat(options.size), weight: .medium, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .shadow(color: .black, radius: options.background ? 0 : 2)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(.black.opacity(options.background ? 0.58 : 0), in: RoundedRectangle(cornerRadius: 7))
                .allowsHitTesting(false)
                .task(id: [options.fps, options.network, options.cpu, options.battery, options.clock]) {
                    await sample()
                }
        }
    }

    private var labels: [String] {
        var values: [String] = []
        if options.clock { values.append(readings.date.formatted(date: .omitted, time: .shortened)) }
        if options.fps { values.append(playing ? readings.fps : "0 FPS") }
        if options.network { values.append("↓ " + (rateText ?? "– KB/s")) }
        if options.speed { values.append("\(speed.formatted())×") }
        if options.time {
            let time = PlaybackGeometry.timestamp(position)
            values.append(duration > 0 ? time + "/" + PlaybackGeometry.timestamp(duration) : time)
        }
        if options.cpu { values.append("CPU " + readings.cpu) }
        if options.battery { values.append("电量 " + readings.battery) }
        return values
    }

    @MainActor private func sample() async {
        let counters = options.fps
        guard counters || options.cpu || options.battery || options.clock else { return }
        let device = UIDevice.current
        let ownsMonitor = options.battery && !device.isBatteryMonitoringEnabled
        if ownsMonitor { device.isBatteryMonitoringEnabled = true }
        defer { if ownsMonitor { device.isBatteryMonitoringEnabled = false } }

        var previous: Snapshot?
        while !Task.isCancelled {
            let now = Snapshot(frames: counters && player.kernel == .vlc ? player.displayed : nil,
                               cpuTime: options.cpu ? cpuSeconds() : nil)
            var next = Readings()
            if counters, let fps = player.mpv?.fps, fps > 0 { next.fps = String(format: "%.0f FPS", fps) }
            if let old = previous, now.uptime > old.uptime {
                let interval = now.uptime - old.uptime
                if options.fps, let frames = now.frames, let last = old.frames, frames >= last {
                    next.fps = String(format: "%.0f FPS", Double(frames - last) / interval)
                }
                if let seconds = now.cpuTime, let last = old.cpuTime, seconds >= last {
                    next.cpu = String(format: "%.0f%%", 100 * (seconds - last) / interval)
                }
            }
            if options.battery && device.batteryLevel >= 0 {
                next.battery = "\(Int((100 * device.batteryLevel).rounded()))%"
            }
            previous = now
            readings = next
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }

    private struct Readings {
        let date = Date()
        var fps = "– FPS"
        var cpu = "–"
        var battery = "–"
    }

    private struct Snapshot {
        let uptime = ProcessInfo.processInfo.systemUptime
        let frames: Int32?
        let cpuTime: Double?
    }

    private func cpuSeconds() -> Double? {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return nil }
        let user = usage.ru_utime
        let system = usage.ru_stime
        return Double(user.tv_sec + system.tv_sec) + Double(user.tv_usec + system.tv_usec) / 1_000_000
    }
}
