import SafariServices
import SwiftUI
import UIKit

struct IssueFeedbackView: View {
    @State private var kind: IssueFeedback.Kind = .problem
    @State private var details = ""
    @State private var media = SelectedMedia()
    @State private var importing = false
    @State private var snapshot: FeedbackDevice?
    @State private var saving = false
    @State private var sending = false
    @State private var submittedNumber: Int?
    @State private var pendingKey: FeedbackKey?
    @State private var saved: URL?
    @State private var failure: String?
    @State private var activeSheet: Presentation?
    @State private var review: Submission?
    @State private var trackingID = UUID()
    @State private var returnedFromGitHub = false
    @FocusState private var editing: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                packageStatus
                descriptionField
                FeedbackMediaPicker(files: $media.files, loading: $importing)
                if let snapshot {
                    FeedbackGroup("设备信息") {
                        VStack(spacing: 11) {
                            ForEach(snapshot.values, id: \.name) { item in
                                LabeledContent {
                                    Text(item.value).multilineTextAlignment(.trailing)
                                } label: {
                                    Text(item.name).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                actions
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 32)
            .disabled(saving || sending)
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("反馈与改进")
        .feedbackPage()
        .task { if snapshot == nil { snapshot = FeedbackDevice() } }
        .onChange(of: details) { invalidate() }
        .onChange(of: kind) { invalidate() }
        .onChange(of: media.files) { invalidate() }
        .onDisappear { if !sending { discardUnusedKey() } }
        .onAppear {
            if submittedNumber != nil, !FeedbackHistory.shared.records.contains(where: { $0.id == trackingID }) {
                invalidate()
            }
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .share(let url):
                FeedbackShare(url: url)
            case .issue(let url):
                IssueAttachmentEditor(url: url)
                    .ignoresSafeArea()
                    .onDisappear {
                        returnedFromGitHub = true
                        Task { await FeedbackHistory.shared.refresh() }
                    }
            }
        }
        .alert(item: $review) { submission in
            let label = submission.button
            return Alert(title: Text("提交到公开的 GitHub Issues？"),
                         message: Text(submission.notice),
                         primaryButton: .default(Text(label)) { submit(submission) },
                         secondaryButton: .cancel(Text("取消")))
        }
        .alert("反馈未完成", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) { Button("好", role: .cancel) {} } message: { Text(failure ?? "") }
    }

    private var packageStatus: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                Image(systemName: "list.clipboard").frame(width: 28)
                Text(sending ? "正在提交反馈…" : saving ? "正在生成反馈包…" : saved?.lastPathComponent ?? "反馈数据已准备就绪")
                    .multilineTextAlignment(.leading)
                Spacer()
                if saving || sending || snapshot == nil { ProgressView() }
                else { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            }
            .padding(.horizontal, 16).frame(minHeight: 58)
            .feedbackPanel()
            Text("反馈包保存在「文件」→「我的 iPhone」→ Beach → Feedback。基础包和含附件的完整包各保留最新一份。")
                .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16)
        }
    }

    private var descriptionField: some View {
        FeedbackGroup("问题描述") {
            VStack(spacing: 12) {
                Picker("反馈类型", selection: $kind) {
                    ForEach(IssueFeedback.Kind.allCases, id: \.self) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                TextField(kind.placeholder, text: $details, axis: .vertical)
                    .lineLimit(7...14)
                    .focused($editing)
                    .frame(minHeight: 150, alignment: .topLeading)
                    .contentShape(Rectangle())
                    .onTapGesture { editing = true }
            }
        }
    }

    private var actions: some View {
        VStack(spacing: 18) {
            if let submittedNumber {
                NavigationLink { FeedbackDetail(id: trackingID) } label: {
                    Label("已提交 #\(submittedNumber) · 查看详情", systemImage: "checkmark.circle")
                        .foregroundStyle(Color.beachAccent).frame(maxWidth: .infinity, minHeight: 58)
                }
            } else {
                Button { prepare(forGitHub: true) } label: {
                    HStack {
                        if sending { ProgressView() }
                        Text(sending ? "正在提交反馈…" : "提交反馈").font(.headline)
                    }.frame(maxWidth: .infinity, minHeight: 58).contentShape(Rectangle())
                }
                .disabled(details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && media.files.isEmpty)
            }
            Button { prepare(forGitHub: false) } label: {
                Label("在其他应用打开", systemImage: "square.and.arrow.up")
                    .font(.headline).frame(maxWidth: .infinity, minHeight: 58)
                    .contentShape(Rectangle())
            }
            Text("反馈包包含上方设备信息及所选原文件。请先检查隐私内容和照片位置信息。")
                .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 16)
            if returnedFromGitHub || submittedNumber != nil {
                NavigationLink { FeedbackHistoryView() } label: {
                    Label("查看本机反馈进度", systemImage: "bubble.left.and.bubble.right")
                        .foregroundStyle(Color.beachAccent)
                }
            }
        }
        .buttonStyle(FeedbackActionStyle())
        .disabled(importing || snapshot == nil)
    }

    private func invalidate() {
        discardUnusedKey()
        saved = nil
        trackingID = UUID()
        submittedNumber = nil
        returnedFromGitHub = false
    }

    private func discardUnusedKey() {
        guard let pendingKey, !FeedbackHistory.shared.records.contains(where: { $0.id == pendingKey.id }) else { return }
        try? pendingKey.remove()
        self.pendingKey = nil
        trackingID = UUID()
    }

    private func prepare(forGitHub: Bool) {
        guard let snapshot, !saving, !sending, !importing else { return }
        editing = false
        let feedback = IssueFeedback(kind: kind, description: details, appVersion: snapshot.appVersion,
                                     iosVersion: snapshot.iosVersion, id: trackingID)
        let files = media.files
        let report = [kind.rawValue, feedback.details, snapshot.report].joined(separator: "\n\n")
        saving = true
        Task {
            defer { saving = false }
            do {
                let package = try await FeedbackArchive.prepare(report: report, media: files)
                let url = package.url
                saved = url
                if !forGitHub {
                    activeSheet = .share(url)
                } else if let relay = FeedbackRelay.configured {
                    let issue = try FeedbackSubmission(id: trackingID, kind: kind, feedback: feedback,
                                                       appVersion: snapshot.appVersion, systemVersion: snapshot.iosVersion,
                                                       attachmentCount: files.count)
                    review = .direct(relay, issue, files.isEmpty ? nil : package.bytes)
                } else if let draft = feedback.draft(withAttachments: !files.isEmpty) {
                    review = .web(trackingID, feedback.title, draft, files.isEmpty ? nil : url.lastPathComponent)
                } else {
                    failure = "无法预填反馈内容，请缩短描述后重试。"
                }
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private func submit(_ submission: Submission) {
        guard !sending, submission.id == trackingID, submittedNumber == nil else { return }
        switch submission {
        case let .web(id, title, draft, _):
            if let body = draft.bodyToCopy { UIPasteboard.general.string = body }
            FeedbackHistory.shared.remember(id: id, title: title)
            activeSheet = .issue(draft.url)
        case let .direct(relay, issue, archive):
            sending = true
            Task {
                defer { sending = false }
                do {
                    let proof = FeedbackKey(id: issue.id, origin: relay.origin)
                    let key = try proof.getOrCreate()
                    pendingKey = proof
                    let number = try await relay.submit(issue, archive: archive, key: key) {
                        FeedbackHistory.shared.remember(id: issue.id, title: issue.title)
                        returnedFromGitHub = true
                        pendingKey = nil
                    }
                    FeedbackHistory.shared.remember(id: issue.id, title: issue.title, number: number)
                    pendingKey = nil
                    submittedNumber = number
                } catch {
                    failure = error.localizedDescription
                }
            }
        }
    }

    private enum Submission: Identifiable {
        case web(UUID, String, IssueFeedback.Draft, String?)
        case direct(FeedbackRelay, FeedbackSubmission, Data?)

        var id: UUID {
            switch self {
            case .web(let id, _, _, _): id
            case .direct(_, let issue, _): issue.id
            }
        }
        var button: String {
            switch self {
            case .web(_, _, let draft, _): draft.bodyToCopy == nil ? "前往 GitHub" : "复制正文并继续"
            case .direct: "确认提交"
            }
        }

        var notice: String {
            guard case let .web(_, _, draft, package) = self else {
                var text = "无需登录。标题、描述、应用版本和系统版本会在 GitHub 公开。请勿填写账号、密码或服务器地址。"
                if case .direct(_, let issue, _) = self, issue.attachmentCount > 0 {
                    text += "\n\n\(issue.attachmentCount) 个原文件和上方设备信息将私密上传，仅供开发者查看，30 天后自动清理。原文件可能包含拍摄位置。"
                }
                return text
            }
            var lines = ["请登录 GitHub 并确认提交。标题、描述和版本将公开，请勿包含账号、密码或服务器地址。"]
            if draft.bodyToCopy != nil { lines.append("正文较长，请将复制的内容粘贴到描述栏。") }
            if let package {
                lines.append("附件尚未上传。请在编辑器点回形针，选择「我的 iPhone → Beach → Feedback → \(package)」。选中即上传，持有链接的人可查看。")
            }
            return lines.joined(separator: "\n\n")
        }
    }

    private enum Presentation: Identifiable {
        case share(URL), issue(URL)
        var id: URL {
            switch self {
            case .share(let url), .issue(let url): return url
            }
        }
    }
}

@Observable
private final class SelectedMedia {
    var files: [URL] = []
    deinit { FeedbackMediaPicker.discard(files) }
}

private struct FeedbackActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.feedbackPanel().opacity(!enabled ? 0.45 : configuration.isPressed ? 0.65 : 1)
    }
}

private struct FeedbackShare: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

private struct IssueAttachmentEditor: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
