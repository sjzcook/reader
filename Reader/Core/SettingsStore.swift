import Foundation
import Combine
import SwiftUI

/// 全局设置的持久化封装。刻意使用 UserDefaults 而不是 @AppStorage，
/// 这样同一个 key 可以被多个视图共享，也方便在启动时统一读写。
@MainActor
final class SettingsStore: ObservableObject {

    @Published var appearance: AppearanceSettings {
        didSet { saveAppearance() }
    }

    /// 导入后是否自动打开
    @Published var openAfterImport: Bool {
        didSet { defaults.set(openAfterImport, forKey: Keys.openAfterImport) }
    }

    /// 分享扩展导入成功时是否震动/提示（扩展内无法控制，这里用于主 App 提示）
    @Published var showImportToast: Bool {
        didSet { defaults.set(showImportToast, forKey: Keys.showToast) }
    }

    /// 阅读渲染引擎（Readium / Foliate）。
    @Published var readerEngine: ReaderEngineKind {
        didSet { defaults.set(readerEngine.rawValue, forKey: Keys.readerEngine) }
    }

    /// 软件界面字体（PostScript 名）。nil 表示系统默认。
    /// 只影响 SwiftUI 界面，不影响书里的正文；正文用 `appearance.fontFamily`。
    @Published var globalFontName: String? {
        didSet {
            if let globalFontName {
                defaults.set(globalFontName, forKey: Keys.globalFontName)
            } else {
                defaults.removeObject(forKey: Keys.globalFontName)
            }
        }
    }

    private let defaults: UserDefaults
    /// App Group 内共享的 UserDefaults，扩展与主 App 都要能读到外观等设置。
    private let sharedDefaults: UserDefaults?

    private enum Keys {
        static let appearance = "reader.appearance"
        static let openAfterImport = "reader.openAfterImport"
        static let showToast = "reader.showImportToast"
        static let pendingImportCount = "reader.pendingImportCount"
        static let readerEngine = "reader.engine"
        static let globalFontName = "reader.globalFontName"
    }

    init() {
        sharedDefaults = UserDefaults(suiteName: FileManager.appGroupIdentifier)
        let store = sharedDefaults ?? .standard
        defaults = store

        if let data = store.data(forKey: Keys.appearance),
           let decoded = try? JSONDecoder().decode(AppearanceSettings.self, from: data) {
            appearance = decoded
        } else {
            appearance = .default
        }

        openAfterImport = store.object(forKey: Keys.openAfterImport) as? Bool ?? true
        showImportToast = store.object(forKey: Keys.showToast) as? Bool ?? true
        globalFontName = store.string(forKey: Keys.globalFontName)
        if let raw = store.string(forKey: Keys.readerEngine),
           let engine = ReaderEngineKind(rawValue: raw) {
            readerEngine = engine
        } else {
            readerEngine = .readium
        }
    }

    private func saveAppearance() {
        guard let data = try? JSONEncoder().encode(appearance) else { return }
        defaults.set(data, forKey: Keys.appearance)
    }

    // MARK: - 分享扩展的交接

    /// 分享扩展每成功导入一本，计数 +1；主 App 回到前台后据此刷新书库。
    static func markPendingImport() {
        let store = UserDefaults(suiteName: FileManager.appGroupIdentifier) ?? .standard
        let count = store.integer(forKey: Keys.pendingImportCount)
        store.set(count + 1, forKey: Keys.pendingImportCount)
    }

    /// 取出并清零待处理计数。
    static func consumePendingImports() -> Int {
        let store = UserDefaults(suiteName: FileManager.appGroupIdentifier) ?? .standard
        let count = store.integer(forKey: Keys.pendingImportCount)
        if count > 0 { store.set(0, forKey: Keys.pendingImportCount) }
        return count
    }
}
