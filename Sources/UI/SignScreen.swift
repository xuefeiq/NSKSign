import SwiftUI
import UniformTypeIdentifiers

struct SignScreen: View {
    @EnvironmentObject var state: AppState

    @State private var bundleIDOverride = ""
    @State private var displayNameOverride = ""
    @State private var inboxIPAs: [URL] = []
    @State private var importing = false

    private var ipaBinding: Binding<URL?> {
        Binding(get: { state.pickedIPA }, set: { state.pickedIPA = $0 })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        importing = false
                        DocumentPicker.present(onImporting: { importing = true }) { result in
                            importing = false
                            switch result {
                            case .success(let url):
                                state.pickedIPA = url
                                refreshInbox()
                            case .failure(let err):
                                if !(err is DocumentPickerCancellation) {
                                    state.errorMessage = err.localizedDescription
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if importing { ProgressView().controlSize(.small) }
                            Label(importing ? "正在导入文件…" : "从文件选一个 .ipa", systemImage: "doc.badge.plus")
                        }
                    }

                    if let ipa = ipaBinding.wrappedValue {
                        HStack {
                            Text(ipa.lastPathComponent)
                                .lineLimit(2)
                            Spacer()
                            Text(InboxStore.fileSizeText(ipa))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Button("清除选择", role: .destructive) {
                            state.pickedIPA = nil
                        }
                        .font(.footnote)
                    }
                } header: {
                    Text("选择 IPA")
                } footer: {
                    Text("点上面按钮直接选文件；也可以在微信里对 IPA 点「用其他应用打开」选无忧签，或在“文件”App 的 我的iPhone/无忧签/Inbox 里放入 IPA 后，从下方列表点选。")
                        .font(.caption)
                }

                if !inboxIPAs.isEmpty {
                    Section("收件箱里的 IPA（点选即用）") {
                        ForEach(inboxIPAs, id: \.self) { url in
                            Button {
                                state.pickedIPA = url
                            } label: {
                                HStack {
                                    Image(systemName: state.pickedIPA == url ? "checkmark.circle.fill" : "doc")
                                        .foregroundStyle(state.pickedIPA == url ? .blue : .secondary)
                                    Text(url.lastPathComponent).lineLimit(2)
                                    Spacer()
                                    Text(InboxStore.fileSizeText(url))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("使用证书") {
                    if state.certs.isEmpty {
                        Text("还没有证书，先去「证书」页导入或登录 Apple ID")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("证书", selection: Binding(
                            get: { state.selectedCertID ?? state.certs.first?.id },
                            set: { state.selectedCertID = $0 }
                        )) {
                            ForEach(state.certs) { c in
                                Text("\(c.alias)  \(c.kind.shortTag)").tag(Optional(c.id))
                            }
                        }
                        if let c = state.selectedCert {
                            LabeledContent("类型", value: c.kind.displayName)
                            LabeledContent("Team", value: c.teamID.isEmpty ? "-" : c.teamID)
                            LabeledContent("到期", value: c.expireText)
                            LabeledContent("设备限制", value: c.isInHouse ? "不限（企业）" : "白名单 \(c.provisionedDevices?.count ?? 0) 台")
                        }
                    }
                }

                Section("可选覆盖") {
                    TextField("Bundle ID（留空则自动）", text: $bundleIDOverride)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("显示名称（留空则用原名）", text: $displayNameOverride)
                }

                Section {
                    Button {
                        startSign()
                    } label: {
                        HStack {
                            Spacer()
                            if state.busy {
                                ProgressView().padding(.trailing, 6)
                            }
                            Text(state.busy ? "正在签名…" : "开始签名")
                                .bold()
                            Spacer()
                        }
                    }
                    .disabled(state.busy || ipaBinding.wrappedValue == nil || state.selectedCert == nil)

                    if state.busy {
                        VStack(alignment: .leading, spacing: 6) {
                            ProgressView(value: state.progress)
                            Text(state.statusText).font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("签名")
            .onAppear { refreshInbox() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                refreshInbox()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                refreshInbox()
            }
        }
    }

    private func refreshInbox() {
        inboxIPAs = InboxStore.list(exts: ["ipa"])
    }

    private func startSign() {
        guard let ipa = ipaBinding.wrappedValue, let cert = state.selectedCert else { return }
        state.sign(
            ipa: ipa,
            cert: cert,
            bundleIDOverride: bundleIDOverride.isEmpty ? nil : bundleIDOverride,
            displayName: displayNameOverride.isEmpty ? nil : displayNameOverride
        )
    }
}
