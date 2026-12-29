import BeachMPV
import MobileVLCKit
import SwiftUI

struct PlayerDiagnostics: View {
    @ObservedObject var playback: Playback
    @Binding var snapshot: VideoSnapshot
    let route: String
    let host: String?
    let segmented: Bool
    let memoryOnly: Bool
    let sourceBitrate: Int?
    @Environment(\.dismiss) private var dismiss
    @State private var track = VideoTrack()

    private var status: String {
        if playback.failed { return "播放中断" }
        if playback.ended { return "播放完毕" }
        if !playback.ready { return "缓冲中" }
        if !playback.playing { return "已暂停" }
        if let mpv = playback.player.mpv {
            if mpv.state.pausedForCache { return "缓冲中" }
            if playback.stalled { return "进度未更新" }
        } else if playback.stalled {
            return "缓冲中"
        }
        return "播放中"
    }

    private var ahead: String {
        let cached = snapshot.ahead(position: playback.position, duration: playback.duration)
        let seconds = max(cached, playback.bufferedEnd - playback.position)
        return seconds > 0 ? String(format: "%.1f 秒", seconds) : "暂无数据"
    }

    private var cache: String {
        if !segmented { return "播放器缓冲" }
        return memoryOnly ? "内存分段" : "本地分段"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "waveform.path.ecg")
                            .foregroundStyle(Color.beachAccent)
                        Text(route).font(.headline)
                        Spacer()
                        Text(status).font(.subheadline).foregroundStyle(.secondary)
                    }
                    if let host {
                        LabeledContent("请求主机") {
                            Text(verbatim: host).multilineTextAlignment(.trailing)
                                .lineLimit(3).truncationMode(.middle)
                        }
                    }
                    LabeledContent("播放内核", value: playback.player.kernel.rawValue)
                    LabeledContent("播放器首帧", value: playback.firstFrameMS.map { "\($0) ms" } ?? "暂未检测到")
                }
                Section("网络与缓冲") {
                    LabeledContent("接收速度", value: playback.traffic.rateText ?? "采样中")
                    LabeledContent("已接收", value: playback.traffic.receivedText ?? "暂无数据")
                    LabeledContent("缓冲方式", value: cache)
                    LabeledContent("已预缓冲（估算）", value: ahead)
                }
                Section("视频") {
                    let size = playback.videoSize
                    if size.width > 0, size.height > 0 {
                        LabeledContent("分辨率", value: "\(Int(size.width)) × \(Int(size.height))")
                    }
                    LabeledContent("视频编码", value: track.codec ?? "未知")
                    if let mpv = playback.player.mpv {
                        if let output = mpv.state.audioOutput {
                            LabeledContent("音频输出", value: output)
                        }
                        let hw = mpv.state.hardware ?? "no"
                        LabeledContent("解码方式", value: hw == "no" ? "软件解码" : hw)
                        if mpv.fps > 0 {
                            LabeledContent("视频帧率", value: String(format: "%.2f fps", mpv.fps))
                        }
                        LabeledContent("视频输出丢帧", value: "\(mpv.state.dropped)")
                        if mpv.state.audioProgressGapMS > 0 {
                            LabeledContent("音频时钟单独推进（最长）", value: "\(mpv.state.audioProgressGapMS) ms")
                        }
                    }
                    if let bitrate = PlaybackDiagnostics.bitrate(track.bitrate) {
                        LabeledContent("视频轨码率", value: bitrate)
                    } else {
                        LabeledContent("源文件码率", value: PlaybackDiagnostics.bitrate(sourceBitrate) ?? "未知")
                    }
                    LabeledContent("播放速度", value: "\(playback.speed.formatted())×")
                }
            }
            .monospacedDigit()
            .beachBackground(grouped: true)
            .navigationTitle("播放信息")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
            .task(id: playback.player) {
                while !Task.isCancelled {
                    track = VideoTrack(player: playback.player)
                    if playback.failed || playback.ended { return }
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private struct VideoTrack {
        var codec: String?
        var bitrate: Int?

        init() {}

        @MainActor init(player engine: PlaybackEngine) {
            if let mpv = engine.mpv {
                codec = mpv.codec
                bitrate = mpv.bitrate
                return
            }
            guard let player = engine.vlc else { return }
            guard let info = player.media?.tracksInformation as? [[String: Any]] else { return }
            let videos = info.filter { $0[VLCMediaTracksInformationType] as? String == VLCMediaTracksInformationTypeVideo }
            let current = videos.first {
                ($0[VLCMediaTracksInformationId] as? NSNumber)?.int32Value == player.currentVideoTrackIndex
            }
            guard let row = current ?? (videos.count == 1 ? videos.first : nil) else { return }
            if let fourCC = row[VLCMediaTracksInformationCodec] as? NSNumber {
                codec = PlaybackDiagnostics.codec(fourCC.uint32Value)
            }
            bitrate = (row[VLCMediaTracksInformationBitrate] as? NSNumber)?.intValue
        }
    }
}
