import SwiftUI

struct PlaybackLoading: View {
    enum Stage: Int {
        case resolving, connecting, buffering, receiving
    }

    let direct: Bool
    let stage: Stage
    var received: String?
    var rate: String?
    var emby = false
    var route: EmbyRoute?
    @AppStorage("beach.osd.startup") private var showLog = true
    @AppStorage("beach.osd.network") private var showNetwork = true

    private var status: String {
        if let route, route.hls {
            return route == .remux ? "正在尝试 Emby 重新封装" : "正在等待 Emby 转码"
        }
        switch stage {
        case .resolving: return direct ? "正在获取直连地址" : "正在获取中转地址"
        case .connecting:
            if emby { return "正在连接 Emby 服务器" }
            return direct ? "正在连接视频源" : "正在连接 Beach 服务器"
        case .buffering: return "正在缓冲视频"
        case .receiving: return received.map { "正在读取视频 · 已接收 " + $0 } ?? "正在读取视频"
        }
    }

    var body: some View {
        PlayerBuffering(rate: showNetwork ? rate : nil, status: showLog ? status : nil)
    }
}

struct PlayerBuffering: View {
    let rate: String?
    var status: String?

    var body: some View {
        VStack(spacing: 9) {
            ProgressView().tint(.white).controlSize(.large)
            if let rate {
                Text(rate).font(.subheadline.weight(.semibold)).monospacedDigit()
            }
            if let status {
                Text(status).font(.footnote).foregroundStyle(.white.opacity(0.78))
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black, radius: 3, y: 1)
        .accessibilityElement(children: .combine)
        .allowsHitTesting(false)
    }
}
