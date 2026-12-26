import SwiftUI

/// 签名配置页（对齐全能签「签名配置 / 签名日志」）：
/// App 名 / Bundle ID / 版本 / 签名后立即安装 / 证书 / 立即签名。
/// 签名成功后停留在完成态：可重新唤起安装、分享 IPA，点「完成」跳到「已签名」。
struct SignConfigView: View {
    let ipaURL: URL

    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var r2 = R2ConfigStore.shared

    @State private var displayName = ""
    @State private var bundleID = ""
    @State private var version = ""
    @State private var loaded = false

    /// 签名完成后是否自动安装/导出（持久化）
    @AppStorage("wysign.installAfterSign") private var installAfterSign = false

    /// 标记最近一次完成是本页发起的，避免进入页面时响应旧记录
    @State private var pendingSign = false
    @State private var shareURL: URL?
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
                Text(r2.isConfigured
                     ? "已配置 R2：开启后签名完成会自动上传并唤起系统安装。iOS 不允许静默安装，仍需在系统弹窗确认；点取消只会关闭弹窗。"
                     : "未配置公网分发：开启后签名完成会打开系统分享。到「设置 → 公网安装（R2）」填好密钥后，可自动上传并一键安装。")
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

            // 按钮、进度与完成操作放在同一个 VStack 行内，避免 Form 画出
            // 一条左侧缩进、连不到边的分隔横线。
            Section {
                VStack(spacing: 12) {
                    if let record = finishedRecord {
                        doneContent(record)
                    } else {
                        signingContent
                    }
                }
                .listRowSeparator(.hidden)
            }
        }
        .navigationTitle("签名配置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { loadMeta() }
        .onChange(of: state.lastSigned?.id) { _ in
            guard pendingSign, let rec = state.lastSigned else { return }
            pendingSign = false
            finishedRecord = rec

            // 只负责唤起系统安装弹窗，不自动关闭页面：
            // 用户在弹窗点“取消”会留在本页，点“完成”才跳转已签名。
            if installAfterSign {
                if r2.isConfigured {
                    installOnline(rec)
                } else {
                    shareURL = state.signedIPAURL(rec)
                }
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
    }

    // MARK: - 签名中 / 初始态

    @ViewBuilder
    private var signingContent: some View {
        Button {
            startSign()
        } label: {
            HStack {
                Spacer()
                if state.busy { ProgressView().padding(.trailing, 6) }
                Text(state.busy ? "请稍候…" : "立即签名")
                    .bold()
                Spacer()
            }
            .padding(.vertical, 13)
            .background(Capsule().fill(Color.accentColor))
            .foregroundColor(.white)
        }
        .buttonStyle(.plain)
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

    // MARK: - 完成态（对标全能签：底部“完成”按钮跳已签名）

    @ViewBuilder
    private func doneContent(_ record: SignedRecord) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
            Text("签名成功，成品已保存到「已签名」")
                .font(.subheadline.weight(.semibold))
            Spacer()
        }

        if installAfterSign && r2.isConfigured && state.busy {
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: state.progress)
                Text(state.statusText.isEmpty ? "正在准备安装…" : state.statusText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }

        if r2.isConfigured {
            WYActionButton(
                title: state.busy ? "正在处理…" : "重新唤起安装",
                systemImage: "icloud.and.arrow.down",
                prominent: false
            ) {
                installOnline(record)
            }
            .disabled(state.busy)
        }

        WYActionButton(title: "分享 IPA", systemImage: "square.and.arrow.up", prominent: false) {
            shareURL = state.signedIPAURL(record)
        }

        WYActionButton(title: "完成", systemImage: nil, prominent: true) {
            finish()
        }
    }

    // MARK: - 动作

    /// 上传到 R2 并唤起系统安装弹窗；不关闭当前页，取消/安装后都由用户手动点完成。
    private func installOnline(_ rec: SignedRecord) {
        Task {
            _ = await state.publishAndInstall(rec)
        }
    }

    /// 关闭签名页并切到「已签名」Tab。
    private func finish() {
        state.selectedTab = 1
        dismiss()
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
        finishedRecord = nil
        state.sign(
            ipa: ipaURL,
            cert: cert,
            bundleIDOverride: bundleID.trimmingCharacters(in: .whitespaces).isEmpty ? nil : bundleID,
            displayName: displayName.trimmingCharacters(in: .whitespaces).isEmpty ? nil : displayName
        )
    }
}

/// 完成态使用的全宽胶囊按钮（主按钮蓝底白字，次按钮浅灰底）。
private struct WYActionButton: View {
    let title: String
    var systemImage: String? = nil
    var prominent: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let systemImage {
                    Image(systemName: systemImage)
                }
                Text(title).bold()
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(
                Capsule().fill(
                    prominent ? Color.accentColor : Color(.secondarySystemFill)
                )
            )
            .foregroundColor(prominent ? .white : .primary)
        }
        .buttonStyle(.plain)
    }
}
