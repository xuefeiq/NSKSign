import UIKit
import UniformTypeIdentifiers

/// 用 UIKit 原生 UIDocumentPickerViewController 选文件。
///
/// 为什么不用 SwiftUI `.fileImporter`：
/// 1. 放在 sheet 里时 fileImporter 容易不弹窗或回调丢失；
/// 2. 部分 iOS 版本对 allowedContentTypes 匹配严格，ipa / p12 / mobileprovision 会被置灰。
/// 这里只传根类型 `.item`（public.item）——除文件夹外任何文件都不会被过滤置灰。
/// 选完后系统（asCopy: true）把文件拷给 App，我们再复制进 Documents/Inbox 永久目录。
enum DocumentPicker {

    static func present(completion: @escaping (Result<URL, Error>) -> Void) {
        DispatchQueue.main.async {
            guard let top = topViewController() else {
                completion(.failure(PickerError.noPresenter))
                return
            }

            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.item], asCopy: true)
            picker.allowsMultipleSelection = false
            let holder = PickerDelegateHolder(completion: completion)
            retainHolder(holder)
            picker.delegate = holder

            top.present(picker, animated: true)
        }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first
        var vc = window?.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }

    // MARK: - 强引用 delegate，回调后释放（delegate 属性本身是 weak）

    private static let lock = NSLock()
    private static var holders: [ObjectIdentifier: PickerDelegateHolder] = [:]

    private static func retainHolder(_ h: PickerDelegateHolder) {
        lock.lock(); holders[ObjectIdentifier(h)] = h; lock.unlock()
    }

    fileprivate static func releaseHolder(_ h: PickerDelegateHolder) {
        lock.lock(); holders[ObjectIdentifier(h)] = nil; lock.unlock()
    }

    fileprivate enum PickerError: LocalizedError {
        case noPresenter
        case emptySelection
        case copyFailed(String)

        var errorDescription: String? {
            switch self {
            case .noPresenter: return "暂时无法弹出文件选择器，请回到桌面重进无忧签再试"
            case .emptySelection: return "没有拿到选中的文件"
            case .copyFailed(let m): return "复制文件到无忧签失败：\(m)"
            }
        }
    }
}

/// 不能加 private，因为直接作为 UIDocumentPickerDelegate 实例被 delegate 属性引用
final class PickerDelegateHolder: NSObject, UIDocumentPickerDelegate {
    private let completion: (Result<URL, Error>) -> Void
    private var finished = false

    init(completion: @escaping (Result<URL, Error>) -> Void) {
        self.completion = completion
        super.init()
    }

    private func finish(_ result: Result<URL, Error>) {
        guard !finished else { return }
        finished = true
        let cb = completion
        DispatchQueue.main.async { [self] in
            cb(result)
            DocumentPicker.releaseHolder(self)
        }
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard let src = urls.first else {
            finish(.failure(DocumentPicker.PickerError.emptySelection))
            return
        }
        let accessed = src.startAccessingSecurityScopedResource()
        defer { if accessed { src.stopAccessingSecurityScopedResource() } }

        do {
            let dest = try InboxStore.copyIntoInbox(src)
            finish(.success(dest))
        } catch {
            finish(.failure(DocumentPicker.PickerError.copyFailed(error.localizedDescription)))
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        // 用户取消：只释放，不弹错误（completion 由调用方忽略取消错误）
        finish(.failure(DocumentPickerCancellation()))
    }
}

/// 取消标记，调用方识别后不提示错误
struct DocumentPickerCancellation: Error {}
