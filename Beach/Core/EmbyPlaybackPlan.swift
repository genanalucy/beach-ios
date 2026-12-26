import Foundation
#if canImport(VideoToolbox)
import VideoToolbox
#endif

enum EmbyPlaybackMode: String, Sendable {
    case automatic, direct, relay

    func routes(strm: Bool) -> [EmbyRoute] {
        switch self {
        case .automatic: return (strm ? [.direct] : []) + [.original, .remux, .transcode]
        case .direct: return [.direct]
        case .relay: return [.original, .remux, .transcode]
        }
    }
}

enum EmbyRoute: String, Sendable {
    case direct, original, remux, transcode

    var hls: Bool { self == .remux || self == .transcode }
    var label: String {
        switch self {
        case .direct: return "视频直连"
        case .original: return "Emby 原画"
        case .remux: return "Emby 重新封装"
        case .transcode: return "Emby 转码"
        }
    }

    var method: String {
        switch self {
        case .direct: return "DirectPlay"
        case .original, .remux: return "DirectStream"
        case .transcode: return "Transcode"
        }
    }

    // Offer original formats to VLC, but use a conservative HLS profile on retry.
    var profile: [String: Any] {
        var video = ["h264", "mpeg4", "mpeg2video", "vp8", "vp9"]
        #if canImport(VideoToolbox)
        if VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) { video.append("hevc") }
        #endif
        let direct = ["Type": "Video", "Container": "mp4,m4v,mov,mkv,avi,ts,mpegts,webm",
                      "VideoCodec": video.joined(separator: ","), "AudioCodec": "aac,mp3,ac3,eac3,dts,flac,opus,vorbis"]
        let hlsProfile: [String: Any] = ["Container": "ts", "Type": "Video", "Protocol": "hls",
            "Context": "Streaming", "VideoCodec": "h264", "AudioCodec": "aac",
            "BreakOnNonKeyFrames": true, "MinSegments": 1, "SegmentLength": 3]
        return ["Name": "Beach iPhone", "MaxStreamingBitrate": 120_000_000,
                "DirectPlayProfiles": hls ? [] : [direct], "TranscodingProfiles": [hlsProfile],
                "CodecProfiles": [], "ContainerProfiles": [], "SubtitleProfiles": []]
    }
}

struct EmbyStream: Sendable {
    let url: URL
    let route: EmbyRoute
    let sessionID: String

    var report: EmbyPlaybackReport { EmbyPlaybackReport(sessionID: sessionID, method: route.method) }
}

/// Each route can be tried at most once per source. A failed decoder resumes
/// the same plan after the failed route, just as a failed URL lookup would.
struct EmbyPlaybackPlan {
    let routes: [EmbyRoute]

    init(mode: EmbyPlaybackMode, strm: Bool, after: EmbyRoute? = nil) {
        let all = mode.routes(strm: strm)
        if let after, let index = all.firstIndex(of: after) {
            routes = Array(all.dropFirst(index + 1))
        } else { routes = all }
    }

    func resolve(_ open: (EmbyRoute) async throws -> EmbyStream) async throws -> EmbyStream {
        var failure: Error = BeachError("没有可用的播放线路。")
        for route in routes {
            try Task.checkCancellation()
            do {
                let stream = try await open(route)
                try Task.checkCancellation()
                return stream
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                if let known = error as? BeachError, known.status == 401 || known.status == 403 { throw error }
                failure = error
            }
        }
        throw failure
    }
}
