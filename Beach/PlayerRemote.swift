import MediaPlayer
import SwiftUI
import UIKit

struct PlayerRemoteSettings: View {
    @AppStorage("beach.remote.enabled") private var enabled = false
    @AppStorage("beach.remote.title") private var title = false
    @AppStorage("beach.remote.skip") private var skip = true
    @AppStorage("beach.remote.seek") private var seek = true

    var body: some View {
        Form {
            Section {
                Toggle("系统媒体控制", isOn: $enabled)
            }
            Section("锁定屏幕与控制中心") {
                Toggle("显示影片名称", isOn: $title)
                Toggle("快退与快进", isOn: $skip)
                Toggle("拖动播放进度", isOn: $seek)
            }
            .disabled(!enabled)
        }
        .beachBackground(grouped: true)
        .navigationTitle("系统媒体控制")
        .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
final class PlayerRemote: ObservableObject {
    private let defaults = UserDefaults.standard
    private var registrations: [(command: MPRemoteCommand, token: Any, previous: Bool)] = []
    private var session: UUID?
    private var isPlaying = false
    private var title = ""
    private var duration: Double = 0
    private var lastPosition: Double = 0
    private var lastRate: Float = 0
    private var lastUpdate: TimeInterval?

    func begin(title: String, toggle: @escaping () -> Void,
               seek: @escaping (Double) -> Void, skip: @escaping (Double) -> Void) {
        end()
        guard defaults.bool(forKey: "beach.remote.enabled") else { return }
        session = UUID()
        self.title = defaults.bool(forKey: "beach.remote.title") ? title : "Beach"

        let commands = MPRemoteCommandCenter.shared()
        register(commands.playCommand) { remote, _ in
            if !remote.isPlaying && remote.canStart { toggle() }
        }
        register(commands.pauseCommand) { remote, _ in
            if remote.isPlaying { toggle() }
        }
        register(commands.togglePlayPauseCommand) { remote, _ in
            if remote.isPlaying || remote.canStart { toggle() }
        }
        register(commands.changePlaybackPositionCommand, enabled: false) { remote, position in
            guard let position, position.isFinite else { return }
            seek(min(max(0, position), remote.duration))
        }

        let forward = defaults.integer(forKey: "beach.play.forward")
        let backward = defaults.integer(forKey: "beach.play.backward")
        let next = forward > 0 ? forward : 10
        let previous = backward > 0 ? backward : 10
        commands.skipForwardCommand.preferredIntervals = [NSNumber(value: next)]
        commands.skipBackwardCommand.preferredIntervals = [NSNumber(value: previous)]
        register(commands.skipForwardCommand, enabled: false) { _, _ in skip(Double(next)) }
        register(commands.skipBackwardCommand, enabled: false) { _, _ in skip(-Double(previous)) }
    }

    private var canStart: Bool {
        UIApplication.shared.applicationState != .background || defaults.bool(forKey: "beach.play.backgroundAudio")
    }

    private func register(_ command: MPRemoteCommand, enabled: Bool = true,
                          action: @escaping @MainActor (PlayerRemote, Double?) -> Void) {
        let id = session
        let token = command.addTarget { [weak self] event in
            let target = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
            Task { @MainActor in
                guard let self, self.session == id else { return }
                action(self, target)
            }
            return .success
        }
        registrations.append((command, token, command.isEnabled))
        command.isEnabled = enabled
    }

    func update(playing: Bool, position: Double, duration: Double, speed: Float) {
        guard session != nil, position.isFinite, duration.isFinite, speed.isFinite else { return }
        guard defaults.bool(forKey: "beach.remote.enabled") else { end(); return }
        let now = ProcessInfo.processInfo.systemUptime
        let rate: Float = playing ? speed : 0
        // iOS advances the time display from this anchor. Republish on seeks and rate changes.
        if let lastUpdate, self.duration == duration, lastRate == rate, isPlaying == playing {
            let elapsed = now - lastUpdate
            let predicted = lastPosition + elapsed * Double(rate)
            if elapsed < 15 && abs(predicted - position) < 1 { return }
        }
        if self.duration != duration || lastUpdate == nil {
            let commands = MPRemoteCommandCenter.shared()
            let skip = duration > 0 && (defaults.object(forKey: "beach.remote.skip") as? Bool ?? true)
            commands.skipForwardCommand.isEnabled = skip
            commands.skipBackwardCommand.isEnabled = skip
            commands.changePlaybackPositionCommand.isEnabled = duration > 0 &&
                (defaults.object(forKey: "beach.remote.seek") as? Bool ?? true)
        }
        self.duration = duration
        isPlaying = playing
        lastPosition = position
        lastRate = rate
        lastUpdate = now
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: max(0, position),
            MPNowPlayingInfoPropertyPlaybackRate: rate,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: speed
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    func end() {
        guard session != nil else { return }
        session = nil
        for registration in registrations {
            registration.command.removeTarget(registration.token)
            registration.command.isEnabled = registration.previous
        }
        registrations.removeAll()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        title = ""
        duration = 0
        isPlaying = false
        lastUpdate = nil
    }
}
