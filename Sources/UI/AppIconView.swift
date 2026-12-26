import SwiftUI

/// 列表左侧的 App 图标：后台从 IPA 提取真实图标，未提取到时显示首字母色块。
struct AppIconView: View {
    /// IPA 文件地址；为 nil 时直接显示占位。
    let ipaURL: URL?
    let initial: String
    let colorHex: String
    var size: CGFloat = 46

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                RoundedRectangle(cornerRadius: size * 0.22, style: .continuous)
                    .fill(Color(hex: colorHex))
                Text(initial)
                    .font(.system(size: size * 0.44, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        .task(id: ipaURL) {
            await load()
        }
    }

    private func load() async {
        image = nil
        guard let url = ipaURL else { return }

        let cached = await Task.detached(priority: .utility) {
            AppIconExtractor.cachedIconURL(forIPA: url)
        }.value

        if let cached,
           let uiImage = UIImage(contentsOfFile: cached.path) {
            image = uiImage
            return
        }

        let extracted = await Task.detached(priority: .utility) {
            AppIconExtractor.extractAndCache(forIPA: url)
        }.value

        if let extracted,
           let uiImage = UIImage(contentsOfFile: extracted.path) {
            image = uiImage
        }
    }
}
