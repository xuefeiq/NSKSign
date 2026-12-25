import SwiftUI
import UniformTypeIdentifiers

struct SignedListView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.openURL) private var openURL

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
                            Text("到「签名」页选一个 IPA 开始")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 24)
                    }
                } else {
                    Section("成品（\(state.signed.count)）") {
                        ForEach(state.signed) { rec in
                            SignedRow(record: rec)
                                .contentShape(Rectangle())
                                .onTapGesture { install(rec) }
                                .swipeActions {
                                    Button(role: .destructive) {
                                        state.deleteSigned(rec)
                                    } label: {
                                        Label("删除", systemImage: "trash")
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
    }

    private func install(_ rec: SignedRecord) {
        guard let urlString = state.makeInstallURL(for: rec),
              let url = URL(string: urlString) else { return }
        openURL(url) { accepted in
            if !accepted {
                state.errorMessage = "无法打开安装链接。请确认本 App 在前台时再点一次。"
            }
        }
    }
}

struct SignedRow: View {
    let record: SignedRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(record.title).font(.headline)
                Spacer()
                Image(systemName: "arrow.down.circle")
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
        .padding(.vertical, 2)
    }
}
