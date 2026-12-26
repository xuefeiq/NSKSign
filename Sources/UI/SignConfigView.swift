import SwiftUI

/// 签名配置页（对齐全能签「签名配置」）：
/// App 名 / Bundle ID / 版本 / 签名后立即安装 / 证书 / 立即签名。
struct SignConfigView: View {
    let ipaURL: URL

    @EnvironmentObject var state: AppState

    @State private var displayName = ""
    @State private var bundleID = ""
    @State private var version = ""
    @State private var loaded = false

    /// 签名完成后是否自动弹出分享/导出（持久化）
    @AppStorage("wysign.installAfterSign") private var installAfterSign = false

    /// 标记最近一次完成是本页发起的，避免进入页面时响应旧记录
    @State private var pendingSign = false
    @State private var shareURL: URL?
    @State private var showDoneAlert = false
    @State private var finishedRecord: SignedRecord?

    private var certBinding: Binding<UUID?> {
        Binding(
            get: { state.selectedCertID ?? state.certs.first?.id },
            set: { state.selectedCertID = $0 }
        )
    }

    var body: some View {
        Form {
            Section {
                TextField("App 名字", text: $displayName)
                    .autocorrectionDisabled()
                TextField("Bundle Identifier（留空按证书自动匹配）", text: $bundleID)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                LabeledContent("版本号") {
                    Text(version.isEmpty ? "读取中…" : version)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle("签名后立即安装", isOn: $installAfterSign)
            } footer: {
                Text("开启后，签名一完成会自动打开系统分享面板，可存储到「文件」、AirDrop 或按提示安装。受 iOS 限制，未配置公网 HTTPS 分发前无法在 App 内静默直接安装。")
                    .font(.caption)
            }

            Section("选择证书") {
                if state.certs.isEmpty {
                    Text("还没有证书，请先到「证书」页导入 p12 和描述文件。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("证书", selection: certBinding) {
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

            Section("安装包") {
                LabeledContent("文件名", value: ipaURL.lastPathComponent)
                LabeledContent("大小", value: InboxStore.fileSizeText(ipaURL))
            }

            Section {
                Button {
                    startSign()
                } label: {
                    HStack {
                        Spacer()
                        if state.busy { ProgressView().padding(.trailing, 6) }
                        Text(state.busy ? "正在签名…" : "立即签名")
                            .bold()
                        Spacer()
                    }
                }
                .disabled(state.busy || state.selectedCert == nil)

                if state.busy {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: state.progress)
                        Text(state.statusText)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("签名配置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { loadMeta() }
        .onChange(of: state.lastSigned?.id) { _ in
            guard pendingSign, let rec = state.lastSigned else { return }
            pendingSign = false
            finishedRecord = rec
            let url = state.signedIPAURL(rec)
            if installAfterSign {
                shareURL = url
            } else {
                showDoneAlert = true
            }
        }
        .onChange(of: state.errorMessage) { msg in
            if msg != nil { pendingSign = false }
        }
        .sheet(isPresented: Binding(
            get: { shareURL != nil },
            set: { if !$0 { shareURL = nil } }
        )) {
            if let url = shareURL {
                ShareSheet(urls: [url])
            }
        }
        .alert("签名完成", isPresented: $showDoneAlert) {
            Button("分享 / 安装") {
                if let rec = finishedRecord { shareURL = state.signedIPAURL(rec) }
            }
            Button("稍后", role: .cancel) {}
        } message: {
            Text("成品已保存到「已签名」页。可分享到「文件」或 AirDrop 后安装。")
        }
    }

    private func loadMeta() {
        guard !loaded else { return }
        loaded = true
        Task.detached {
            let item = IPALibraryItem(url: ipaURL)
            await MainActor.run {
                if displayName.isEmpty { displayName = item.displayName }
                if version.isEmpty { version = item.version }
            }
        }
    }

    private func startSign() {
        guard let cert = state.selectedCert else { return }
        pendingSign = true
        state.sign(
            ipa: ipaURL,
            cert: cert,
            bundleIDOverride: bundleID.trimmingCharacters(in: .whitespaces).isEmpty ? nil : bundleID,
            displayName: displayName.trimmingCharacters(in: .whitespaces).isEmpty ? nil : displayName
        )
    }
}
