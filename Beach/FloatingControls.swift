import SwiftUI

struct FloatingControls: View {
    let playing: Bool
    let position: Double
    let duration: Double
    let swiping: Bool
    let marks: [ViewingMark]
    let onMark: (() -> Void)?
    let onToggle: () -> Void
    let onSeek: (Double) -> Void
    let onStow: () -> Void
    let onExpand: () -> Void
    let onResize: () -> Void
    var onScrubbing: (Bool) -> Void = { _ in }

    @GestureState private var preview: Double? = nil

    private var elapsed: some View {
        Text(PlaybackGeometry.timestamp(preview ?? position))
            .allowsHitTesting(false)
    }

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < 260
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    if compact { elapsed.minimumScaleFactor(0.8) }
                    Spacer(minLength: 0)
                    if let onMark {
                        ViewingMarkButton(compact: true, action: onMark)
                            .disabled(duration <= 0)
                    }
                    control("xmark", "暂停并收起", onStow)
                }
                .padding(.leading, 44)
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    control(playing ? "pause.fill" : "play.fill", playing ? "暂停" : "播放", onToggle)
                    if !compact { elapsed }
                    timeline.padding(.horizontal, 8)
                    if proxy.size.width >= 330 && duration > 0 {
                        Text(PlaybackGeometry.timestamp(duration)).allowsHitTesting(false)
                    }
                    control("pip.enter", "暂停并收起", onStow)
                    control("arrow.up.left.and.arrow.down.right", "全屏播放", onExpand)
                        .accessibilityAction(named: "切换小窗大小") { onResize() }
                }
            }
            .font(.system(size: 11, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .lineLimit(1)
            .foregroundStyle(.white)
            .buttonStyle(.plain)
            .overlay {
                if swiping || preview != nil {
                    Text("\(PlaybackGeometry.timestamp(preview ?? position)) / \(PlaybackGeometry.timestamp(duration))")
                        .font(.system(size: 13, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(.black.opacity(0.68), in: Capsule())
                        .allowsHitTesting(false)
                }
            }
            .background {
                LinearGradient(colors: [.black.opacity(0.56), .clear, .clear, .black.opacity(0.78)],
                               startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: preview != nil) { _, active in onScrubbing(active) }
        .onDisappear { if preview != nil { onScrubbing(false) } }
    }

    private func control(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .shadow(radius: 2)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
    }

    private var timeline: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let progress = CGFloat(min(1, max(0, (preview ?? position) / max(1, duration))))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.4))
                Capsule().fill(Color.sea).frame(width: width * progress)
                ViewingHearts(marks: marks, duration: duration, compact: true)
                    .frame(width: width, height: 16)
                    .offset(y: -9)
                    .allowsHitTesting(false)
                Circle().fill(.white)
                    .frame(width: 9, height: 9)
                    .offset(x: width * progress - 4.5)
            }
            .frame(height: 3)
            .frame(height: 44)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($preview) { event, time, _ in
                    time = target(event.location.x, width: width)
                }
                .onEnded { event in onSeek(target(event.location.x, width: width)) })
        }
        .frame(height: 44)
        .accessibilityElement()
        .accessibilityLabel("播放进度")
        .accessibilityValue(PlaybackGeometry.timestamp(preview ?? position))
        .accessibilityAdjustableAction { direction in
            onSeek(min(duration, max(0, position + (direction == .increment ? 10 : -10))))
        }
        .allowsHitTesting(duration > 0)
        .accessibilityHidden(duration <= 0)
        .opacity(duration > 0 ? 1 : 0)
    }

    private func target(_ x: CGFloat, width: CGFloat) -> Double {
        Double(min(1, max(0, x / max(1, width)))) * duration
    }
}

struct FloatingTab: View {
    let onResume: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            Image(systemName: "play.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(.white)
                .shadow(radius: 2)
                .frame(width: 54, height: 32)
                .background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
                .padding(.leading, 6)
                .frame(height: 44)
                .contentShape(Rectangle())
                .onTapGesture(perform: onResume)
                .accessibilityLabel("继续播放")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onResume() }

            Image(systemName: "xmark")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color(white: 0.32))
                .frame(width: 36, height: 44)
                .contentShape(Rectangle())
                .onTapGesture(perform: onClose)
                .accessibilityLabel("关闭播放器")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onClose() }
        }
    }
}
