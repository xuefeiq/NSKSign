import SwiftUI

/// 设置页「公网安装（Cloudflare R2）」表单内容。
struct R2SettingsContent: View {
    @ObservedObject private var store = R2ConfigStore.shared

    @State private var account = ""
    @State private var bucket = ""
    @State private var base = ""
    @State private var ak = ""
    @State private var sk = ""
    @State private var savedHint = false

    var body: some View {
        Group {
            TextField("Account ID", text: $account)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("桶名", text: $bucket)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("公开访问域名", text: $base)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            TextField("Access Key ID", text: $ak)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            SecureField(
                store.secretAccessKey.isEmpty ? "Secret Access Key" : "已保存（留空表示不修改）",
                text: $sk
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()

            Button {
                store.save(
                    accountID: account,
                    bucket: bucket,
                    publicBase: base,
                    accessKeyID: ak,
                    secretAccessKey: sk
                )
                sk = ""
                savedHint = true
            } label: {
                Label("保存 R2 配置", systemImage: "checkmark.circle.fill")
            }

            if savedHint {
                Text("已保存。签名完成后可自动上传并唤起安装。")
                    .font(.caption2)
                    .foregroundStyle(.green)
            } else if store.isConfigured {
                Text("当前配置完整，可在签名后使用一键安装。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("还缺 Access Key / Secret Key：在 R2「管理 API 令牌」创建，权限选「对象读和写」并限定到本桶。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            account = store.accountID
            bucket = store.bucket
            base = store.publicBase
            ak = store.accessKeyID
        }
    }
}
