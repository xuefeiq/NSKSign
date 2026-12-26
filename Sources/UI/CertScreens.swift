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
                    Text("导入证书全程不联网；Apple ID 自签需联网向苹果申请证书（M2）。")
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
            .sheet(isPresented: $showingImport) {
                ImportCertSheet()
                    .environmentObject(state)
            }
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
    @State private var pickingP12 = false
    @State private var pickingProfile = false

    var body: some View {
        NavigationStack {
            Form {
                Section("证书文件") {
                    Button {
                        pickingP12 = true
                    } label: {
                        Label(p12URL?.lastPathComponent ?? "选择 .p12 文件",
                              systemImage: "key.horizontal")
                    }
                    Button {
                        pickingProfile = true
                    } label: {
                        Label(profileURL?.lastPathComponent ?? "选择 .mobileprovision 文件",
                              systemImage: "doc.text")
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
            .fileImporter(isPresented: $pickingP12, allowedContentTypes: PickerTypes.p12) { r in
                if case .success(let u) = r { _ = u.startAccessingSecurityScopedResource(); p12URL = u }
            }
            .fileImporter(isPresented: $pickingProfile, allowedContentTypes: PickerTypes.provision) { r in
                if case .success(let u) = r { _ = u.startAccessingSecurityScopedResource(); profileURL = u }
            }
        }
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
