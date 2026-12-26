import SwiftUI

struct BeachSupportSection: View {
    var body: some View {
        Section {
            NavigationLink { BeachUpdates() } label: {
                Label("检查更新", systemImage: "arrow.down.circle")
            }
            NavigationLink { FeedbackCenter() } label: {
                Label("反馈中心", systemImage: "bubble.left.and.bubble.right")
            }
        } footer: {
            Text("Beach \(BeachVersion.current.displayName) · Build \(BeachVersion.currentBuild)")
        }
    }
}

private struct BeachUpdates: View {
    @State private var releases: [BeachRelease] = []
    @State private var checking = false
    @State private var error: String?
    @State private var attempt = 0

    var body: some View {
        List {
            Section {
                LabeledContent("当前版本", value: "\(BeachVersion.current.displayName) (\(BeachVersion.currentBuild))")
                if checking {
                    ProgressView("正在检查更新…")
                } else if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button("重试", systemImage: "arrow.clockwise") { attempt += 1 }
                } else if let latest = releases.first {
                    if latest.version > BeachVersion.current {
                        Label("发现新版本 \(latest.version.displayName)", systemImage: "arrow.up.circle.fill")
                            .foregroundStyle(Color.beachAccent)
                    } else if latest.version == BeachVersion.current {
                        Label("已是最新版本", systemImage: "checkmark.circle")
                    } else {
                        Label("本机版本比公开版本更新", systemImage: "info.circle")
                    }
                } else {
                    Text("暂无可下载的版本").foregroundStyle(.secondary)
                }
            }
            if let latest = releases.first {
                Section("更新日志") {
                    ReleaseNotes(release: latest)
                }
                if latest.version >= BeachVersion.current {
                    Section {
                        Link(destination: latest.downloadURL) {
                            LabeledContent {
                                Text(ByteCountFormatter.string(fromByteCount: latest.size, countStyle: .file))
                            } label: {
                                Label("下载 IPA", systemImage: "arrow.down.to.line")
                            }
                        }
                    } footer: {
                        Text("未签名 IPA，需自行签名安装。升级时请沿用原签名账号和应用标识。")
                    }
                }
                if releases.count > 1 {
                    Section("历史版本") {
                        ForEach(releases.dropFirst()) { release in
                            DisclosureGroup(release.version.displayName) {
                                ReleaseNotes(release: release)
                            }
                        }
                    }
                }
            }
            Section {
                Link(destination: BeachRelease.page) {
                    Label("在 GitHub 查看全部版本", systemImage: "arrow.up.right.square")
                }
            }
        }
        .beachBackground(grouped: true)
        .navigationTitle("检查更新")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: attempt) { await check() }
        .refreshable { await check() }
    }

    @MainActor
    private func check() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        error = nil
        do {
            let result = try await BeachRelease.fetch()
            guard !Task.isCancelled else { return }
            releases = result
        } catch {
            guard !Task.isCancelled else { return }
            self.error = (error as? BeachError)?.message ?? "无法读取版本信息，请检查网络或打开 GitHub 下载页。"
        }
    }
}

private struct ReleaseNotes: View {
    let release: BeachRelease

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(release.title).font(.headline)
            Text(release.notes.isEmpty ? "此版本未提供更新说明。" : release.notes)
                .font(.subheadline).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .textSelection(.enabled)
        .padding(.vertical, 4)
    }
}
