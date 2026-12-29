import SwiftUI

struct ViewingHearts: View {
    let marks: [ViewingMark]
    let duration: Double
    var compact = false

    var body: some View {
        GeometryReader { bounds in
            if duration.isFinite && duration > 0 {
                let width = bounds.size.width
                let edge = min(width / 2, compact ? 5 : 7)
                ForEach(marks) { mark in
                    let x = width * CGFloat(mark.position / duration)
                    Image(systemName: "heart.fill")
                        .font(.system(size: compact ? 10 : 14, weight: .bold))
                        .foregroundStyle(.pink)
                        .shadow(color: .black.opacity(0.75), radius: 1)
                        .position(x: min(width - edge, max(edge, x)), y: bounds.size.height / 2)
                }
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct PlayerTimeline: View {
    let position: Double
    let duration: Double
    let bufferedEnd: Double
    let cached: [Range<Double>]?
    let marks: [ViewingMark]
    let seekable: Bool
    @Binding var preview: Double?
    @ObservedObject var frames: ScrubFrames
    let showPreview: Bool
    var previewOrigin: Double? = nil
    let onEnd: (Bool) -> Void
    let onStep: (Double) -> Void
    @State private var drag: TimelineDrag?
    @GestureState private var touching = false
    @State private var precise = false
    @AppStorage("beach.ui.remaining") private var remaining = false
    @AppStorage("beach.play.forward") private var forward = 10
    @AppStorage("beach.play.backward") private var backward = 10
    var gestures = GesturePreferences()

    var body: some View {
        GeometryReader { row in
            timeline(rowWidth: row.size.width)
                .coordinateSpace(name: "playerTimeline")
        }
        .frame(height: 44)
    }

    private func timeline(rowWidth: CGFloat) -> some View {
        let time = preview ?? position
        let fraction = CGFloat(min(1, max(0, time / max(1, duration))))
        return HStack(spacing: 14) {
            Text(PlaybackGeometry.timestamp(position)).fixedSize()
            GeometryReader { proxy in
                let width = proxy.size.width
                let x = width * fraction
                let active = preview != nil
                let playhead = width * CGFloat(min(1, max(0, position / max(1, duration))))
                let end = width * CGFloat(min(1, bufferedEnd / max(1, duration)))
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.20))
                    if let cached {
                        ForEach(cached, id: \.self) { range in
                            Capsule().fill(Color(white: 0.69))
                                .frame(width: width * CGFloat(range.upperBound - range.lowerBound))
                                .offset(x: width * CGFloat(range.lowerBound))
                        }
                    }
                    Capsule().fill(.white).frame(width: playhead)
                    if cached == nil && end > playhead {
                        // A one-second range is narrower than the thumb for long movies.
                        let mark = active ? 2.0 : 9.0
                        Capsule().fill(Color(white: 0.69))
                            .frame(width: min(width - playhead, max(CGFloat(mark), end - playhead)))
                            .offset(x: playhead)
                    }
                    if active {
                        Capsule().fill(Color.sea.opacity(0.72))
                            .frame(width: abs(x - playhead)).offset(x: min(x, playhead))
                    }
                }
                .frame(width: width, height: active ? 7 : 5)
                .clipShape(Capsule())
                .overlay(alignment: .leading) {
                    Circle().fill(.white)
                        .frame(width: active ? 17 : 10, height: active ? 17 : 10)
                        .shadow(color: .black.opacity(0.25), radius: 3)
                        .offset(x: x - (active ? 8.5 : 5))
                }
                .frame(width: width, height: 44)
                .overlay { ViewingHearts(marks: marks, duration: duration).offset(y: -11) }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        .updating($touching) { _, state, _ in state = true }
                        .onChanged { value in
                            guard seekable && duration > 0 else { return }
                            var state = drag ?? TimelineDrag(start: value.startLocation.x, current: fraction, width: width)
                            state.update(x: value.location.x, vertical: value.translation.height, width: width)
                            precise = abs(value.translation.height) > 48
                            drag = state
                            preview = Double(state.fraction) * duration
                        }
                        .onEnded { _ in finish(false) }
                )
                .allowsHitTesting(seekable)
                .overlay(alignment: .topLeading) {
                    if let preview, showPreview, rowWidth >= 116 {
                        let start = proxy.frame(in: .named("playerTimeline")).minX
                        let card = TimelinePreviewLayout(rowWidth: rowWidth, trackStart: start, thumbX: x)
                        ScrubPreview(frames: frames, target: preview, origin: previewOrigin ?? position,
                                     width: card.width)
                            .fixedSize()
                            .offset(x: card.offsetX, y: -(card.width * 9 / 16 + (precise ? 58 : 34)))
                            .transaction { $0.animation = nil }
                    }
                }
            }
            .frame(height: 44)
            .onChange(of: touching) { _, active in
                if !active && drag != nil { finish(true) }
            }
            Text(remaining && duration > 0 ? "−" + PlaybackGeometry.timestamp(duration - time)
                 : PlaybackGeometry.timestamp(duration)).fixedSize()
        }
        .font(.system(size: 12, weight: .medium, design: .rounded)).monospacedDigit()
        .overlay(alignment: .top) {
            if precise {
                Text("精细定位").padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.black.opacity(0.72), in: Capsule()).offset(y: -14)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("播放进度")
        .accessibilityValue(PlaybackGeometry.timestamp(time))
        .accessibilityAdjustableAction { direction in
            if seekable { onStep(Double(direction == .increment ? forward : -backward)) }
        }
        .sensoryFeedback(.selection, trigger: touching && gestures.timelineHaptic)
    }

    private func finish(_ cancelled: Bool) {
        guard drag != nil else { return }
        drag = nil
        precise = false
        onEnd(cancelled)
    }
}

struct ScrubPreview: View {
    @ObservedObject var frames: ScrubFrames
    let target: Double
    let origin: Double
    let width: CGFloat

    var body: some View {
        let delta = target - origin
        VStack(spacing: 0) {
            ZStack {
                Color.black
                if let image = frames.image {
                    Image(uiImage: image).resizable().scaledToFit()
                    if let shown = frames.displayedTime, frames.showingKeyframe || abs(shown - target) > 1 {
                        HStack(spacing: 4) {
                            Image(systemName: "film")
                            Text(PlaybackGeometry.timestamp(shown))
                        }
                        .font(.caption2.monospacedDigit())
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.black.opacity(0.7), in: Capsule())
                        .padding(5)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    }
                } else if frames.unavailable {
                    Label("暂无预览", systemImage: "video.slash").font(.caption)
                } else {
                    ProgressView().controlSize(.small).tint(.white)
                }
            }
            .frame(width: width, height: width * 9 / 16)
            HStack(spacing: 6) {
                Text(PlaybackGeometry.timestamp(target)).fontWeight(.semibold)
                Text((delta < 0 ? "−" : "+") + PlaybackGeometry.timestamp(abs(delta)))
                    .foregroundStyle(Color.sea)
            }
            .font(.system(size: 12, weight: .medium, design: .rounded))
            .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
            .frame(width: width - 8, height: 26)
        }
        .frame(width: width)
        .foregroundStyle(.white)
        .background(Color(white: 0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.45)) }
        .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
        .allowsHitTesting(false)
        .accessibilityIdentifier("scrub-preview")
    }
}
