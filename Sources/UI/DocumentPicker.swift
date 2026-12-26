import UIKit
import UniformTypeIdentifiers

/// 用 UIKit 原生 UIDocumentPickerViewController 选文件。
///
/// 为什么不用 SwiftUI `.fileImporter`：
/// 1. 放在 sheet 里时 fileImporter 容易不弹窗或回调丢失；
/// 2. 部分 iOS 版本对 allowedContentTypes 匹配严格，ipa / p12 / mobileprovision 会被置灰。
/// 这里只传根类型 `.item`（public.item）——除文件夹外任何文件都不会被过滤置灰。
/// 选完后系统（asCopy: true）把文件拷给 App，我们再复制进 Documents/Inbox 永久目录。
/// 复制在后台线程执行（文件提供程序 / iCloud 下载可能耗时），并通过 onImporting 通知 UI 显示进度。
enum DocumentPicker {

    static func present(onImporting: (() -> Void)? = nil,
                        completion: @escaping (Result<URL, Error>) -> Void) {
        DispatchQueue.main.async {
            guard let top = topViewController() else {
                completion(.failure(PickerError.noPresenter))
                return
            }

            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.item], asCopy: true)
            picker.allowsMultipleSelection = false
            let holder = PickerDelegateHolder(onImporting: onImporting, completion: completion)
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
            case .copyFailed(let m): return m
            }
        }
    }
}

/// 不能加 private，因为下面要在 extension 里遵守 UIDocumentPickerDelegate
final class PickerDelegateHolder: NSObject, UIDocumentPickerDelegate {
    private let completion: (Result<URL, Error>) -> Void
    private let onImporting: (() -> Void)?
    private var finished = false

    init(onImporting: (() -> Void)?,
         completion: @escaping (Result<URL, Error>) -> Void) {
        self.onImporting = onImporting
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

        // 先在主线程拿到安全作用域；复制可能涉及文件提供程序下载，放后台执行。
        let accessed = src.startAccessingSecurityScopedResource()
        DispatchQueue.main.async { [onImporting] in onImporting?() }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { if accessed { src.stopAccessingSecurityScopedResource() } }
            do {
                let dest = try InboxStore.copyIntoInbox(src)
                DispatchQueue.main.async {
                    self?.finish(.success(dest))
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                DispatchQueue.main.async {
                    self?.finish(.failure(DocumentPicker.PickerError.copyFailed(message)))
                }
            }
        }
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        // 用户取消：只释放，不弹错误（completion 由调用方忽略取消错误）
        finish(.failure(DocumentPickerCancellation()))
    }
}

/// 取消标记，调用方识别后不提示错误
struct DocumentPickerCancellation: Error {}
