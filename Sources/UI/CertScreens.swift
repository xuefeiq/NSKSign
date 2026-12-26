import SwiftUI
import UniformTypeIdentifiers

struct CertScreens: View {
    @EnvironmentObject var state: AppState
    @State private var showingImport = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        showingImport = true
                    } label: {
                        Label("导入证书（p12 + 描述文件）", systemImage: "square.and.arrow.down")
                    }
                    NavigationLink {
                        AppleIDPlaceholderView()
                    } label: {
                        Label("Apple ID 自签", systemImage: "person.crop.circle.badge.checkmark")
                    }
                } footer: {
                    Text("导入证书全程不联网；也可在微信里用“其他应用打开”把 p12 / 描述文件直接发到无忧签。")
                }

                Section("已有证书（\(state.certs.count)）") {
                    if state.certs.isEmpty {
                        Text("暂无").foregroundStyle(.secondary)
                    }
                    ForEach(state.certs) { c in
                        CertRow(cert: c)
                            .swipeActions {
                                Button(role: .destructive) {
                                    state.deleteCert(c)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                    }
                }
            }
            .navigationTitle("证书")
            .onAppear { consumeOpenImportFlag() }
            .onChange(of: state.openCertImport) { newValue in
                if newValue { consumeOpenImportFlag() }
            }
            .sheet(isPresented: $showingImport) {
                ImportCertSheet()
                    .environmentObject(state)
            }
        }
    }

    private func consumeOpenImportFlag() {
        if state.openCertImport {
            state.openCertImport = false
            showingImport = true
        }
    }
}

// MARK: - 单行

struct CertRow: View {
    let cert: CertBundle

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(cert.alias).font(.headline)
                Spacer()
                Text(cert.kind.shortTag)
                    .font(.caption2)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.15))
                    .clipShape(Capsule())
            }
            Text("Team \(cert.teamID.isEmpty ? "-" : cert.teamID)")
                .font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Text("到期 \(cert.expireText)")
                Text(cert.isInHouse ? "不限设备" : "\(cert.provisionedDevices?.count ?? 0) 台")
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

// MARK: - 导入表单

struct ImportCertSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var p12URL: URL?
    @State private var profileURL: URL?
    @State private var password = ""
    @State private var alias = ""
    @State private var localError: String?
    @State private var inboxFiles: [URL] = []
    @State private var prefilled = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        pickFile { url in
                            p12URL = url
                        }
                    } label: {
                        Label(p12URL?.lastPathComponent ?? "选择 .p12 文件",
                              systemImage: "key.horizontal")
                    }
                    if let p = p12URL {
                        HStack {
                            Text("已选").foregroundStyle(.secondary)
                            Spacer()
                            Text(InboxStore.fileSizeText(p)).font(.caption).foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }

                    Button {
                        pickFile { url in
                            profileURL = url
                        }
                    } label: {
                        Label(profileURL?.lastPathComponent ?? "选择 .mobileprovision 文件",
                              systemImage: "doc.text")
                    }
                    if let pr = profileURL {
                        HStack {
                            Text("已选").foregroundStyle(.secondary)
                            Spacer()
                            Text(InboxStore.fileSizeText(pr)).font(.caption).foregroundStyle(.secondary)
                        }
                        .font(.caption)
                    }
                } header: {
                    Text("证书文件")
                } footer: {
                    Text("按钮已换成系统原生选择器，不会再因格式置灰。也可以从下面「收件箱文件」列表里直接点选。")
                        .font(.caption)
                }

                if !inboxFiles.isEmpty {
                    Section("收件箱文件（点选填入）") {
                        ForEach(inboxFiles, id: \.self) { url in
                            let isP12 = ["p12", "pfx"].contains(url.pathExtension.lowercased())
                            Button {
                                if isP12 { p12URL = url } else { profileURL = url }
                            } label: {
                                HStack {
                                    Image(systemName: isP12 ? "key" : "doc.badge.gearshape")
                                        .foregroundStyle(.blue)
                                    Text(url.lastPathComponent).lineLimit(2)
                                    Spacer()
                                    Text(isP12 ? "作为 p12" : "作为描述文件")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("密码与备注") {
                    SecureField("p12 密码（导出时设置的）", text: $password)
                    TextField("备注名（可空）", text: $alias)
                }

                Section {
                    Button("导入") {
                        guard let p = p12URL, let pr = profileURL else { return }
                        state.importCertificate(p12: p, profile: pr,
                                                password: password, alias: alias)
                        dismiss()
                    }
                    .disabled(p12URL == nil || profileURL == nil || password.isEmpty)
                }
            }
            .navigationTitle("导入证书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
            .onAppear {
                if !prefilled {
                    prefilled = true
                    if p12URL == nil { p12URL = state.importPrefillP12 }
                    if profileURL == nil { profileURL = state.importPrefillProfile }
                }
                refreshInbox()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                refreshInbox()
            }
            // sheet 内独立 alert，绝不静默吞错误
            .alert("提示", isPresented: Binding(
                get: { localError != nil },
                set: { if !$0 { localError = nil } }
            )) {
                Button("知道了", role: .cancel) { localError = nil }
            } message: {
                Text(localError ?? "")
            }
        }
    }

    private func pickFile(onPicked: @escaping (URL) -> Void) {
        DocumentPicker.present { result in
            switch result {
            case .success(let url):
                onPicked(url)
            case .failure(let err):
                if !(err is DocumentPickerCancellation) {
                    localError = err.localizedDescription
                }
            }
        }
    }

    private func refreshInbox() {
        inboxFiles = InboxStore.list(exts: ["p12", "pfx", "mobileprovision"])
    }
}

// MARK: - Apple ID 占位

struct AppleIDPlaceholderView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("M2 里程碑").font(.headline)
            Text("需要 anisette 服务提供苹果的会话头，再用 SRP 登录、处理 2FA、申请开发证书。")
                .font(.footnote).foregroundStyle(.secondary)
            Text("限制：免费账号 7 天、最多 3 个 App、App ID 上限 10 个。")
                .font(.footnote).foregroundStyle(.secondary)
            Spacer()
        }
        .padding()
        .navigationTitle("Apple ID 自签")
    }
}
