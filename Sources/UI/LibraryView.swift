import SwiftUI

/// 底部第 1 个 Tab：资源（收件箱里的 IPA）。
/// 点 IPA 进入签名配置页；支持导入、分享、删除。
struct LibraryView: View {
    @EnvironmentObject var state: AppState

    @State private var items: [IPALibraryItem] = []
    @State private var path = NavigationPath()
    @State private var searchText = ""
    @State private var importing = false
    @State private var shareURL: URL?

    private var filtered: [IPALibraryItem] {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.displayName.localizedCaseInsensitiveContains(q)
            || $0.bundleID.localizedCaseInsensitiveContains(q)
            || $0.fileName.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if items.isEmpty {
                    emptySection
                } else {
                    ForEach(filtered) { item in
                        NavigationLink(value: item.url) {
                            LibraryRow(item: item)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                delete(item)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            Button {
                                shareURL = item.url
                            } label: {
                                Label("分享", systemImage: "square.and.arrow.up")
                            }
                            .tint(.blue)
                        }
                    }
                }
            }
            .navigationTitle("资源")
            .searchable(text: $searchText, prompt: "搜索 App / Bundle ID")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        importFile()
                    } label: {
                        if importing {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("导入", systemImage: "plus")
                        }
                    }
                    .disabled(importing)
                }
            }
            .navigationDestination(for: URL.self) { url in
                SignConfigView(ipaURL: url)
            }
            .onAppear { reload() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                reload()
            }
        }
        .sheet(isPresented: Binding(
            get: { shareURL != nil },
            set: { if !$0 { shareURL = nil } }
        )) {
            if let url = shareURL { ShareSheet(urls: [url]) }
        }
        .onChange(of: state.pickedIPA) { url in
            // 从微信/文件 App 用「用其他应用打开」导入后，直接进签名配置页
            guard let url else { return }
            reload()
            path.append(url)
            state.pickedIPA = nil
        }
    }

    private var emptySection: some View {
        Section {
            VStack(alignment: .center, spacing: 14) {
                Image(systemName: "tray")
                    .font(.system(size: 44))
                    .foregroundStyle(.secondary)
                Text("还没有 IPA")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .multilineTextAlignment(.center)
                Text("点右上角 + 选择 IPA，或在微信/文件 App 里用「用其他应用打开」发到无忧签。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                Button {
                    importFile()
                } label: {
                    ImportIPAButtonLabel()
                }
                .buttonStyle(ImportIPAButtonStyle())
                .padding(.top, 6)
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.vertical, 30)
        }
    }

    private func reload() {
        let urls = InboxStore.list(exts: ["ipa"])
        Task.detached {
            let mapped = urls.map { IPALibraryItem(url: $0) }
            await MainActor.run { items = mapped }
        }
    }

    private func importFile() {
        importing = true
        DocumentPicker.present(onImporting: { importing = true }) { result in
            importing = false
            switch result {
            case .success(let url):
                let ext = url.pathExtension.lowercased()
                if ext == "ipa" {
                    reload()
                } else {
                    // p12 / mobileprovision 等交给 AppState 跳到证书流程
                    state.classifyImportedFile(url)
                }
            case .failure(let err):
                if !(err is DocumentPickerCancellation) {
                    state.errorMessage = err.localizedDescription
                }
            }
        }
    }

    private func delete(_ item: IPALibraryItem) {
        try? FileManager.default.removeItem(at: item.url)
        reload()
    }
}

private struct LibraryRow: View {
    let item: IPALibraryItem

    var body: some View {
        HStack(spacing: 12) {
            AppIconView(
                ipaURL: item.url,
                initial: item.initial,
                colorHex: IPALibraryItem.palette[item.tintIndex]
            )
            VStack(alignment: .leading, spacing: 3) {
                Text(item.displayName)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                Text(summaryLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !item.bundleID.isEmpty {
                    Text(item.bundleID)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Text(item.fileName)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 4)
    }

    private var summaryLine: String {
        var parts: [String] = []
        if !item.version.isEmpty { parts.append("V\(item.version)") }
        parts.append(item.sizeText)
        return parts.joined(separator: " | ")
    }
}

/// 没有真实图标资源时的首字母色块（AppIconView 内部也使用同一视觉）。
struct AppIconTile: View {
    let initial: String
    let colorHex: String
    var size: CGFloat = 46

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
            .fill(Color(hex: colorHex))
            .frame(width: size, height: size)
            .overlay {
                Text(initial)
                    .font(.system(size: size * 0.44, weight: .bold))
                    .foregroundStyle(.white)
            }
    }
}

extension Color {
    init(hex: String) {
        let hex = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: hex).scanHexInt64(&int)
        let r, g, b: UInt64
        switch hex.count {
        case 6:
            (r, g, b) = ((int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF)
        default:
            (r, g, b) = (59, 130, 246)
        }
        self.init(.sRGB, red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255)
    }
}

/// 资源空态主按钮内容：加号默认弱化，按下时与文字同亮度，
/// 避免左侧图标抢眼，造成“文字没在按钮里居中”的错觉。
private struct ImportIPAButtonLabel: View {
    @Environment(\.wysignButtonPressed) private var pressed

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white.opacity(pressed ? 1.0 : 0.55))
            Text("导入 IPA")
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
        }
    }
}

private struct ImportIPAButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .environment(\.wysignButtonPressed, configuration.isPressed)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(
                Capsule()
                    .fill(Color(.systemBlue))
                    .brightness(configuration.isPressed ? -0.12 : 0)
            )
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct WYButtonPressedKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var wysignButtonPressed: Bool {
        get { self[WYButtonPressedKey.self] }
        set { self[WYButtonPressedKey.self] = newValue }
    }
}
