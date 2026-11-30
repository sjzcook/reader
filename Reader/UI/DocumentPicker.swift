import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 系统文件选择器，直接用 UIKit 的 `UIDocumentPickerViewController`。
///
/// 取代原来的 SwiftUI `.fileImporter`：后者拿不到 picker 本身，
/// 既没法指定起始目录、也没法控制扩展名显示，iCloud 未下载的文件
/// 在某些 iOS 16/17 版本上还会「选完不回调」。
///
/// 用法（挂在 sheet 上，选完由调用方负责关掉 sheet）：
/// ```swift
/// .sheet(item: $activeSheet) { _ in
///     DocumentPicker(
///         contentTypes: [.epub],
///         onPick: { urls in activeSheet = nil; handlePicked(urls) },
///         onCancel: { activeSheet = nil }
///     )
/// }
/// ```
///
/// 两个实现要点：
/// - `asCopy: true`：picker 先把文件复制进 App 的临时目录再交给我们。
///   不依赖 security-scoped 授权何时失效，iCloud / 第三方网盘也不用再做
///   下载协调；导入管线（`ImportService`）会立刻把副本复制进书库。
/// - picker 自己按「取消」时只会 dismiss 它自己，嵌在 sheet 里会留下
///   一页空白，所以 `onCancel` 必须把 `isPresented` 置回 false。
struct DocumentPicker: UIViewControllerRepresentable {

    /// 允许选择的类型。
    var contentTypes: [UTType]

    /// 是否允许一次选多本。
    var allowsMultipleSelection: Bool

    /// 起始目录；nil 时跟随系统（最近使用 / iCloud Drive / 我的 iPhone）。
    var directoryURL: URL?

    /// 选中文件后回调。`asCopy = true` 时这些是 App 临时目录里的副本。
    var onPick: ([URL]) -> Void

    /// 用户按「取消」时回调（下滑关掉 sheet 由 SwiftUI 自己处理）。
    var onCancel: () -> Void

    init(
        contentTypes: [UTType] = [.epub],
        allowsMultipleSelection: Bool = true,
        directoryURL: URL? = nil,
        onPick: @escaping ([URL]) -> Void,
        onCancel: @escaping () -> Void = {}
    ) {
        self.contentTypes = contentTypes
        self.allowsMultipleSelection = allowsMultipleSelection
        self.directoryURL = directoryURL
        self.onPick = onPick
        self.onCancel = onCancel
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: true)
        picker.delegate = context.coordinator
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.shouldShowFileExtensions = true
        picker.directoryURL = directoryURL
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {
        // sheet 里控制器会被复用，闭包可能已经换了新的一份，同步给 coordinator。
        context.coordinator.onPick = onPick
        context.coordinator.onCancel = onCancel
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick, onCancel: onCancel)
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {

        var onPick: ([URL]) -> Void
        var onCancel: () -> Void

        init(onPick: @escaping ([URL]) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard !urls.isEmpty else {
                onCancel()
                return
            }
            onPick(urls)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onCancel()
        }
    }
}
