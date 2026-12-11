import Foundation
import UIKit
import WebKit

/// foliate-js 回传的阅读位置。
struct FoliateLocation: Equatable {
    var cfi: String?
    var fraction: Double
    var index: Int
    var tocLabel: String?
}

struct FoliateOpenResult {
    var toc: [TOCEntry]
    var fixedLayout: Bool
}

enum FoliateError: LocalizedError {
    case server(String)
    case notReady
    case openFailed(code: String, message: String)

    var errorDescription: String? {
        switch self {
        case .server(let message): return "渲染服务不可用：\(message)"
        case .notReady: return "渲染引擎没有在预期时间内就绪"
        case .openFailed(_, let message): return message
        }
    }
}

/// foliate-js 的宿主：本地 HTTP 服务 + WKWebView + 消息桥。
///
/// 书籍字节由 `LocalHTTPServer` 以 Range 方式提供，zip.js 在 JS 侧按需解压；
/// 原生侧只负责下发排版参数、接收位置/点击/外链事件。
@MainActor
final class FoliateSession: NSObject {

    let book: Book
    private(set) var appearance: AppearanceSettings
    private(set) var customFonts: [ImportedFont]
    private let server = LocalHTTPServer()
    private(set) var webView: WKWebView!

    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var isReady = false
    private(set) var isOpen = false
    private var appearanceTask: Task<Void, Never>?

    var onLocation: (@MainActor (FoliateLocation) -> Void)?
    var onError: (@MainActor (String) -> Void)?
    var onFatalError: (@MainActor (String) -> Void)?
    var onExternalLink: (@MainActor (URL) -> Void)?
    var onCenterTap: (@MainActor () -> Void)?
    /// 仿真翻页模式下，书页里的点击/滑动只把方向交回来，由原生播放动画。
    var onPageTurn: (@MainActor (Int) -> Void)?

    private static let messageHandlerName = "modu"
    private static let assetsFolder = "foliate"
    /// 单章解压后的上限。超过就回退 Readium——整本多大无所谓，Range 只取当前章。
    private static let maxSectionBytes = 24 * 1024 * 1024

    init(book: Book, appearance: AppearanceSettings, customFonts: [ImportedFont] = []) {
        self.book = book
        self.appearance = appearance
        self.customFonts = customFonts
        super.init()
        configureWebView()
    }

    // MARK: - 启动与打开

    func prepare() async throws {
        try await server.start()
        guard server.port > 0 else {
            throw FoliateError.server("本地渲染服务没有拿到端口")
        }
        guard let resources = Bundle.main.resourceURL else {
            throw FoliateError.server("拿不到应用资源目录")
        }
        let assets = resources.appendingPathComponent(Self.assetsFolder, isDirectory: true)
        guard FileManager.default.fileExists(atPath: assets.appendingPathComponent("shell.html").path) else {
            throw FoliateError.server("应用包内缺少 foliate/shell.html")
        }
        server.serveDirectory(at: "/s/\(server.token)/foliate/", directory: assets)
        // 自定义字体文件也走同一个回环服务，供 book 的 @font-face 加载。
        server.serveDirectory(at: "/s/\(server.token)/fonts/", directory: FileManager.fontsURL)

        guard let shell = URL(string: "http://127.0.0.1:\(server.port)/s/\(server.token)/foliate/shell.html") else {
            throw FoliateError.server("无法构造渲染页地址")
        }
        webView.load(URLRequest(url: shell))
        try await waitForReady(timeout: 12)
    }

    func open(restore: FoliateStoredLocation?, viewport: CGSize) async throws -> FoliateOpenResult {
        let path = "/s/\(server.token)/book/\(book.id.uuidString)"
        server.serveFile(at: path, fileURL: book.fileURL)
        let bookURL = "http://127.0.0.1:\(server.port)\(path)"

        var lastLocation: Any = NSNull()
        if let restore {
            var dict: [String: Any] = ["fraction": restore.fraction]
            if let cfi = restore.cfi { dict["cfi"] = cfi }
            lastLocation = dict
        }

        let options: [String: Any] = [
            "css": foliateCSS(for: appearance),
            "layout": appearance.foliateLayout(viewport: viewport),
            "lastLocation": lastLocation,
            "maxSectionBytes": Self.maxSectionBytes,
        ]

        let value = try await call(
            "return await window.modu.openBook(url, options)",
            arguments: ["url": bookURL, "options": options]
        )
        guard let result = value as? [String: Any] else {
            throw FoliateError.openFailed(code: "bad_result", message: "渲染引擎返回了无法解析的结果")
        }
        guard (result["ok"] as? Bool) == true else {
            throw FoliateError.openFailed(
                code: result["code"] as? String ?? "open_failed",
                message: result["message"] as? String ?? "打开这本书失败"
            )
        }

        isOpen = true
        return FoliateOpenResult(
            toc: Self.tocEntries(from: result["toc"]),
            fixedLayout: result["fixedLayout"] as? Bool ?? false
        )
    }

    // MARK: - 运行时操作

    func scheduleAppearance(_ appearance: AppearanceSettings, viewport: CGSize) {
        self.appearance = appearance
        guard isOpen else { return }
        let css = foliateCSS(for: appearance)
        let layout = appearance.foliateLayout(viewport: viewport)
        appearanceTask?.cancel()
        appearanceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard let self, !Task.isCancelled, self.isOpen else { return }
            _ = try? await self.call(
                "return await window.modu.setAppearance(css, layout)",
                arguments: ["css": css, "layout": layout]
            )
        }
    }

    /// 字体库增删后重新下发 CSS（如果当前选中的正是自定义字体）。
    func updateCustomFonts(_ fonts: [ImportedFont], viewport: CGSize) {
        customFonts = fonts
        scheduleAppearance(appearance, viewport: viewport)
    }

    /// 拼出下发给 foliate 的完整 CSS：正文排版 + 当前自定义阅读字体的 @font-face。
    private func foliateCSS(for appearance: AppearanceSettings) -> String {
        let base = appearance.foliateStylesheet
        guard !appearance.publisherStyles,
              let selected = appearance.fontFamily,
              let font = customFonts.first(where: { $0.familyName == selected })
        else { return base }

        let family = font.familyName.replacingOccurrences(of: "\"", with: "\\\"")
        let file = font.fileName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? font.fileName
        let face = """
        @font-face { font-family: "\(family)"; src: url("http://127.0.0.1:\(server.port)/s/\(server.token)/fonts/\(file)"); }
        """
        return base.isEmpty ? face : base + "\n" + face
    }

    func go(to target: String) {
        guard isOpen else { return }
        Task { [weak self] in
            _ = try? await self?.call(
                "return await window.modu.goTo(target)",
                arguments: ["target": target]
            )
        }
    }

    func go(toFraction fraction: Double) {
        guard isOpen else { return }
        Task { [weak self] in
            _ = try? await self?.call(
                "return await window.modu.goToFraction(fraction)",
                arguments: ["fraction": fraction]
            )
        }
    }

    /// 瞬时翻一页（不带动画）。返回 false 表示已经到书首/书尾。
    /// 仿真翻页时由 `FoliateReadingContainer` 先截屏，再调用这里。
    func turnPage(_ direction: Int) async -> Bool {
        guard isOpen else { return false }
        let raw: Any?
        do {
            raw = try await call(
                "return await window.modu.turnPage(direction)",
                arguments: ["direction": direction]
            )
        } catch {
            return false
        }
        guard let value = raw else { return false }
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        return false
    }

    func close() {
        appearanceTask?.cancel()
        appearanceTask = nil
        if let pending = readyContinuation {
            readyContinuation = nil
            pending.resume(throwing: FoliateError.notReady)
        }
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
        webView?.stopLoading()
        webView?.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: nil)
        server.stop()
        isOpen = false
        isReady = false
    }

    // MARK: - WebView

    private func configureWebView() {
        let controller = WKUserContentController()
        controller.add(self, name: Self.messageHandlerName)

        let configuration = WKWebViewConfiguration()
        configuration.userContentController = controller
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.bounces = false
        webView.scrollView.contentInset = .zero
        webView.allowsBackForwardNavigationGestures = false
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isInspectable = true
        self.webView = webView
    }

    private func waitForReady(timeout: TimeInterval) async throws {
        if isReady { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            readyContinuation = continuation
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                guard let self, let pending = self.readyContinuation else { return }
                self.readyContinuation = nil
                pending.resume(throwing: FoliateError.notReady)
            }
        }
    }

    private func call(_ body: String, arguments: [String: Any] = [:]) async throws -> Any? {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Any?, Error>) in
            webView.callAsyncJavaScript(body, arguments: arguments, in: nil, in: .page) { result in
                switch result {
                case .success(let value): continuation.resume(returning: value)
                case .failure(let error): continuation.resume(throwing: error)
                }
            }
        }
    }

    fileprivate func handle(_ message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }

        switch type {
        case "ready":
            isReady = true
            readyContinuation?.resume()
            readyContinuation = nil
        case "relocate":
            onLocation?(FoliateLocation(
                cfi: body["cfi"] as? String,
                fraction: Self.number(body["fraction"]),
                index: Int(Self.number(body["index"])),
                tocLabel: body["tocLabel"] as? String
            ))
        case "tap":
            if (body["zone"] as? String) == "center" { onCenterTap?() }
        case "turn":
            onPageTurn?(Int(Self.number(body["direction"])))
        case "external-link":
            if let href = body["href"] as? String, let url = URL(string: href) {
                onExternalLink?(url)
            }
        case "error":
            onError?(body["message"] as? String ?? "渲染出错")
        default:
            break
        }
    }

    fileprivate func failReady(_ error: Error) {
        guard let pending = readyContinuation else { return }
        readyContinuation = nil
        pending.resume(throwing: FoliateError.server(error.localizedDescription))
    }

    private static func number(_ value: Any?) -> Double {
        if let double = value as? Double { return double }
        if let number = value as? NSNumber { return number.doubleValue }
        return 0
    }

    private static func tocEntries(from value: Any?) -> [TOCEntry] {
        guard let items = value as? [[String: Any]] else { return [] }
        return items.enumerated().map { index, item in
            let label = (item["label"] as? String)?.trimmed.nonEmpty ?? "未命名章节"
            return TOCEntry(
                id: "foliate-\(index)",
                title: label,
                href: item["href"] as? String ?? "",
                level: item["level"] as? Int ?? 0,
                link: nil
            )
        }
    }
}

// MARK: - 消息桥

extension FoliateSession: WKScriptMessageHandler {
    nonisolated func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        Task { @MainActor [weak self] in
            self?.handle(message)
        }
    }
}

// MARK: - 导航

extension FoliateSession: WKNavigationDelegate {
    nonisolated func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }
        if url.scheme == "about" || url.scheme == "blob" || url.scheme == "data" || url.host == "127.0.0.1" {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        if navigationAction.navigationType == .linkActivated,
           let scheme = url.scheme,
           ["http", "https", "mailto", "tel"].contains(scheme) {
            Task { @MainActor in UIApplication.shared.open(url) }
        }
    }

    nonisolated func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        Task { @MainActor [weak self] in
            self?.failReady(error)
        }
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        Task { @MainActor [weak self] in
            self?.onFatalError?("渲染进程被系统回收（通常是内存压力）")
        }
    }
}

extension FoliateSession: WKUIDelegate {
    nonisolated func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url, url.scheme?.hasPrefix("http") == true {
            Task { @MainActor in UIApplication.shared.open(url) }
        }
        return nil
    }
}
