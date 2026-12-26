import SwiftUI
import UniformTypeIdentifiers

struct MPVQualitySettings: View {
    private typealias Quality = MPVQualityOptions
    @AppStorage(Quality.presetKey) private var preset = Quality.Preset.original
    @AppStorage(Quality.toneKey) private var tone = Quality.Tone.auto
    @AppStorage(Quality.interpolationKey) private var interpolation = false
    @AppStorage(Quality.shaderKey) private var selected = ""
    @State private var names: [String] = []
    @State private var importing = false
    @State private var reading = false
    @State private var message: String?
    private let shaders = MPVShaders()

    var body: some View {
        Form {
            Section {
                Picker("画质预设", selection: $preset) {
                    Text("原始").tag(Quality.Preset.original)
                    Text("高清").tag(Quality.Preset.enhanced)
                    Text("Anime4K").tag(Quality.Preset.anime)
                    if !selected.isEmpty { Text("自定义").tag(Quality.Preset.custom) }
                }
                Picker("HDR 色调映射", selection: $tone) {
                    Text("自动").tag(Quality.Tone.auto)
                    Text("BT.2390").tag(Quality.Tone.bt2390)
                    Text("Reinhard").tag(Quality.Tone.reinhard)
                    Text("Hable").tag(Quality.Tone.hable)
                }
                Toggle("显示插值补帧", isOn: $interpolation)
            } footer: {
                Text("下次打开视频生效。显示插值可能增加耗电或出现重影。")
            }
            Section {
                ForEach(names, id: \.self) { name in
                    Button {
                        selected = name
                        preset = .custom
                    } label: {
                        HStack {
                            Text(name).foregroundStyle(.primary)
                            Spacer()
                            if selected == name && preset == .custom {
                                Image(systemName: "checkmark").foregroundStyle(Color.beachAccent)
                            }
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) { remove(name) } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
                Button { importing = true } label: {
                    Label(reading ? "正在导入" : "导入着色器", systemImage: "square.and.arrow.down")
                }
                .disabled(reading)
            } header: {
                Text("自定义着色器")
            } footer: {
                Text("仅限可信的 .glsl 或 .hook 文件，单个文件不超过 4 MB。")
            }
        }
        .navigationTitle("MPV 画质")
        .navigationBarTitleDisplayMode(.inline)
        .beachBackground(grouped: true)
        .onAppear {
            names = shaders.names
            if !names.contains(selected) { clearSelection() }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data]) { result in
            do { install(try result.get()) }
            catch { message = error.localizedDescription }
        }
        .alert("着色器操作失败", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(message ?? "") }
    }

    private func install(_ url: URL) {
        reading = true
        Task { @MainActor in
            defer { reading = false }
            do {
                let name = try await Task.detached(priority: .userInitiated) { [shaders] in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try shaders.install(url)
                }.value
                names = shaders.names
                selected = name
                preset = .custom
            } catch { message = error.localizedDescription }
        }
    }

    private func clearSelection() {
        if preset == .custom { preset = .original }
        selected = ""
    }

    private func remove(_ name: String) {
        do {
            try shaders.remove(name)
            names = shaders.names
            if selected == name { clearSelection() }
        } catch { message = error.localizedDescription }
    }
}
