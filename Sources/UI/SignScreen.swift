import SwiftUI
import UniformTypeIdentifiers

struct SignScreen: View {
    @EnvironmentObject var state: AppState

    @State private var ipaURL: URL?
    @State private var ipaName = ""
    @State private var showPicker = false
    @State private var bundleIDOverride = ""
    @State private var displayNameOverride = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("选择 IPA") {
                    Button {
                        showPicker = true
                    } label: {
                        Label(ipaName.isEmpty ? "从文件选一个 .ipa" : ipaName,
                              systemImage: "doc.badge.plus")
                    }
                    if ipaURL != nil {
                        Button("清除选择", role: .destructive) {
                            ipaURL = nil; ipaName = ""
                        }
                        .font(.footnote)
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
                    .disabled(state.busy || ipaURL == nil || state.selectedCert == nil)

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
            .fileImporter(
                isPresented: $showPicker,
                allowedContentTypes: [.data, .archive],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    _ = url.startAccessingSecurityScopedResource()
                    ipaURL = url
                    ipaName = url.lastPathComponent
                case .failure(let err):
                    state.errorMessage = err.localizedDescription
                }
            }
        }
    }

    private func startSign() {
        guard let ipa = ipaURL, let cert = state.selectedCert else { return }
        state.sign(
            ipa: ipa,
            cert: cert,
            bundleIDOverride: bundleIDOverride.isEmpty ? nil : bundleIDOverride,
            displayName: displayNameOverride.isEmpty ? nil : displayNameOverride
        )
    }
}
