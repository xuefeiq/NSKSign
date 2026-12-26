import SwiftUI

struct SignedListView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject private var r2 = R2ConfigStore.shared

    @State private var shareURL: URL?

    var body: some View {
        NavigationStack {
            List {
                if state.signed.isEmpty {
                    Section {
                        VStack(spacing: 10) {
                            Image(systemName: "shippingbox")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text("还没有签过包").font(.headline)
                            Text("到「资源」页点一个 IPA，配置后开始签名")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    }
                } else {
                    Section("成品（\(state.signed.count)）") {
                        ForEach(state.signed) { rec in
                            SignedRow(record: rec, ipaURL: state.signedIPAURL(rec))
                                .contentShape(Rectangle())
                                .onTapGesture { share(rec) }
                                .swipeActions(edge: .trailing) {
                                    Button(role: .destructive) {
                                        state.deleteSigned(rec)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                    Button {
                                        share(rec)
                                    } label: {
                                        Label("分享", systemImage: "square.and.arrow.up")
                                    }
                                    .tint(.blue)
                                    if r2.isConfigured {
                                        Button {
                                            Task { await state.publishAndInstall(rec) }
                                        } label: {
                                            Label("在线安装", systemImage: "icloud.and.arrow.down")
                                        }
                                        .tint(.green)
                                    }
                                }
                        }
                    }
                }
            }
            .navigationTitle("已签名")
            .overlay {
                if state.busy {
                    VStack(spacing: 8) {
                        ProgressView(value: state.progress).frame(width: 160)
                        Text(state.statusText).font(.footnote)
                    }
                    .padding()
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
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

    private func share(_ rec: SignedRecord) {
        let url = state.signedIPAURL(rec)
        guard FileManager.default.fileExists(atPath: url.path) else {
            state.errorMessage = "成品文件已丢失，请重新签名"
            return
        }
        shareURL = url
    }
}

struct SignedRow: View {
    let record: SignedRecord
    let ipaURL: URL

    private var initial: String {
        let name = record.title.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "?" : String(name.prefix(1)).uppercased()
    }

    private var colorHex: String {
        IPALibraryItem.palette[abs(record.title.hashValue) % IPALibraryItem.palette.count]
    }

    var body: some View {
        HStack(spacing: 12) {
            AppIconView(
                ipaURL: ipaURL,
                initial: initial,
                colorHex: colorHex,
                size: 44
            )
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(record.title).font(.headline)
                    Spacer()
                    Image(systemName: "square.and.arrow.up")
                        .foregroundStyle(.tint)
                }
                Text(record.bundleID)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                HStack(spacing: 10) {
                    Text("v\(record.version)")
                    Text(record.certAlias)
                    Text(record.expireHint)
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
