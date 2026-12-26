import Foundation

struct MPVQualityOptions {
    enum Preset: String { case original, enhanced, anime, custom }
    enum Tone: String { case auto, bt2390 = "bt.2390", reinhard, hable }
    static let presetKey = "beach.mpv.quality"
    static let toneKey = "beach.mpv.tone"
    static let interpolationKey = "beach.mpv.interpolation"
    static let shaderKey = "beach.mpv.shader"

    let options: [String: String]

    static func current(defaults: UserDefaults = .standard,
                        shaders: MPVShaders = MPVShaders(),
                        animeURL: URL? = Bundle.main.url(forResource: "Anime4K_Upscale_CNN_x2_S",
                                                         withExtension: "glsl")) -> Self {
        let preset = Preset(rawValue: defaults.string(forKey: presetKey) ?? "") ?? .original
        let tone = Tone(rawValue: defaults.string(forKey: toneKey) ?? "") ?? .auto
        var values = ["tone-mapping": tone.rawValue]
        switch preset {
        case .original: break
        case .enhanced:
            values["scale"] = "spline36"
            values["cscale"] = "spline36"
            values["deband"] = "yes"
        case .anime:
            // bloc97/Anime4K 7684e958, MIT. The shader skips images that need little upscaling.
            values["glsl-shaders"] = animeURL?.path
        case .custom:
            if let name = defaults.string(forKey: shaderKey), let url = shaders.file(name) {
                values["glsl-shaders"] = url.path
            }
        }
        if defaults.bool(forKey: interpolationKey) {
            values["video-sync"] = "display-resample"
            values["interpolation"] = "yes"
            values["tscale"] = "oversample"
        }
        return Self(options: values)
    }
}

struct MPVShaders: Sendable {
    let directory: URL
    private static let limit = 4 * 1024 * 1024

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory,
                                                              in: .userDomainMask)[0].appendingPathComponent("MPVShaders")
    }

    private func valid(_ name: String) -> Bool {
        // mpv uses ':' between entries in its shader path list on Apple platforms.
        !name.hasPrefix(".") && !name.contains("/") && !name.contains(":") &&
        ["glsl", "hook"].contains((name as NSString).pathExtension.lowercased())
    }

    func file(_ name: String) -> URL? {
        guard valid(name) else { return nil }
        let url = directory.appendingPathComponent(name)
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true else { return nil }
        return url
    }

    var names: [String] {
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return contents.filter { file($0) != nil }.sorted()
    }

    func install(_ url: URL) throws -> String {
        let name = url.lastPathComponent
        guard valid(name), url.isFileURL else { throw BeachError("请选择 .glsl 或 .hook 文件，文件名不能含冒号。") }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: Self.limit + 1) ?? Data()
        guard data.count <= Self.limit else { throw BeachError("着色器最大为 4 MB。") }
        guard !data.contains(0), let source = String(data: data, encoding: .utf8),
              source.split(whereSeparator: \.isNewline).contains(where: { $0.hasPrefix("//!HOOK ") }) else {
            throw BeachError("未识别到 MPV 着色器，请检查文件内容。")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw BeachError("已存在同名着色器，请先删除或重命名。")
        }
        try data.write(to: target, options: .atomic)
        return name
    }

    func remove(_ name: String) throws {
        guard let url = file(name) else { return }
        try FileManager.default.removeItem(at: url)
    }
}
