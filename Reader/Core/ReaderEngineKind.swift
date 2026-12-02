import Foundation

/// 可选的阅读渲染引擎。
///
/// 两套引擎共用同一份书库、导入链路和阅读进度模型，只有「怎么把书排版出来」不同：
/// - `readium`：Readium 的 `EPUBNavigatorViewController`（默认）
/// - `foliate`：内嵌 foliate-js，WKWebView 里按需解压渲染（大文件更省内存）
enum ReaderEngineKind: String, Codable, CaseIterable, Identifiable {
    case readium
    case foliate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .readium: return "Readium"
        case .foliate: return "Foliate"
        }
    }

    var detail: String {
        switch self {
        case .readium:
            return "原生渲染，功能最完整；会把 Readium 的排版样式注入书里。"
        case .foliate:
            return "网页渲染，按需读取压缩包，大文件更省内存；「原书版式」下不会注入任何 CSS。"
        }
    }
}
