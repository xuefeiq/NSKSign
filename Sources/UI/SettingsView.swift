import SwiftUI

/// 底部第 4 个 Tab：设置。
/// 统一文件导入、缓存清理、版本与证书信息、安装说明。
struct SettingsView: View {
    @EnvironmentObject var state: AppState

    @State private var importing = false
    @State private var cacheBytes: Int64 = 0
    @State private var showClearDone = false

    private var versionText: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = info?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("文件导入") {
                    Button {
                        importFile()
                    } label: {
                        HStack(spacing: 10) {
                            if importing { ProgressView().controlSize(.small) }
                            Label("导入文件", systemImage: "folder.badge.plus")
                        }
                    }
                    .disabled(importing)

                    Text("支持 .ipa / .p12 / .mobileprovision：IPA 自动归入「资源」；证书和描述文件会跳到「证书」页，按提示输入 p12 密码即可。也可以在微信或「文件」App 里用「用其他应用打开」发到无忧签。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("存储") {
                    LabeledContent("签名临时缓存", value: ByteCountFormatter.string(fromByteCount: cacheBytes, countStyle: .file))
                    Button(role: .destructive) {
                        state.clearCaches()
                        refreshCacheSize()
                        showClearDone = true
                    } label: {
                        Label("清理临时缓存", systemImage: "trash")
                    }
                    .disabled(state.busy)
                }

                Section("证书") {
                    LabeledContent("已导入证书", value: "\(state.certs.count) 个")
                    if let c = state.selectedCert {
                        LabeledContent("当前证书", value: c.alias)
                        LabeledContent("到期时间", value: c.expireText)
                        LabeledContent("类型", value: c.isInHouse ? "企业（不限设备）" : "设备白名单")
                    } else {
                        Text("尚未选择证书").foregroundStyle(.secondary)
                    }
                }

                Section("关于") {
                    LabeledContent("版本", value: versionText)
                    LabeledContent("Bundle ID", value: "com.wysign.app")
                    LabeledContent("签名引擎", value: "zsign（端内）")
                }

                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("签名后怎么安装？")
                            .font(.subheadline.weight(.semibold))
                        Text("1. 签名完成后在「已签名」页点成品，用系统分享存到「文件」或 AirDrop，再用电脑端工具/Apple Configurator 安装；\n2. 企业证书包也可放到公网 HTTPS 地址，通过 itms-services 描述文件安装；\n3. 直接访问 127.0.0.1 的本地安装链接由系统安装守护进程发起，无法回到本 App，因此不可用。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }

                Section {
                    VStack(spacing: 4) {
                        Text("无忧签 WYSign")
                            .font(.footnote.weight(.semibold))
                        Text(versionText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text("com.wysign.app")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
            }
            .navigationTitle("设置")
            .onAppear { refreshCacheSize() }
            .alert("已清理", isPresented: $showClearDone) {
                Button("好", role: .cancel) {}
            } message: {
                Text("签名临时文件已清理，不影响已签名成品和证书。")
            }
        }
    }

    private func refreshCacheSize() {
        cacheBytes = state.cacheSize()
    }

    private func importFile() {
        importing = true
        DocumentPicker.present(onImporting: { importing = true }) { result in
            importing = false
            switch result {
            case .success(let url):
                state.classifyImportedFile(url)
            case .failure(let err):
                if !(err is DocumentPickerCancellation) {
                    state.errorMessage = err.localizedDescription
                }
            }
        }
    }
}
