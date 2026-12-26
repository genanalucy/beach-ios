import AVKit
import SwiftUI

struct PlayerRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.tintColor = .white
        picker.activeTintColor = .systemMint
        picker.accessibilityLabel = "选择播放设备"
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

struct PlayerStatusLine: View {
    let title: String
    @State private var battery = -1

    var body: some View {
        Text(title).lineLimit(1).truncationMode(.middle)
            .padding(.horizontal, 74)
            .frame(maxWidth: .infinity, minHeight: 24)
            .overlay(alignment: .leading) {
                Text(Date(), style: .time).lineLimit(1).minimumScaleFactor(0.75).frame(maxWidth: 70, alignment: .leading)
            }
            .overlay(alignment: .trailing) {
                if battery >= 0 {
                    HStack(spacing: 4) {
                        Text("\(battery)%")
                        Image(systemName: "battery.\(min(4, (battery + 12) / 25) * 25)percent")
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(battery < 20 ? Color.red : Color.green, .white)
                    }
                }
            }
            .font(.system(size: 12, weight: .medium)).monospacedDigit()
            .task {
                let device = UIDevice.current
                let previous = device.isBatteryMonitoringEnabled
                device.isBatteryMonitoringEnabled = true
                defer { device.isBatteryMonitoringEnabled = previous }
                while !Task.isCancelled {
                    battery = Int((100 * device.batteryLevel).rounded())
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                }
            }
    }
}

struct PlayerShareFrame: UIViewControllerRepresentable {
    let image: UIImage

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [image], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
