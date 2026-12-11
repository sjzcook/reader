import SwiftUI
import UIKit
import ReadiumShared
import ReadiumNavigator

/// Readium 导航器的 SwiftUI 容器。
///
/// 注意：这里不能把 `publication` 等参数捕获进构造闭包并放到 `makeUIViewController` 里，
/// 否则 SwiftUI 每次重算 body 都会带上新闭包。改为在需要时从 `self` 读取。
struct ReadiumReaderView: UIViewControllerRepresentable {
    let publication: Publication
    let engine: ReadiumEngine
    let appearance: AppearanceSettings
    let initialLocator: Locator?
    /// 用户导入的字体。通过 Readium 的 `@font-face` 注入，而不是依赖
    /// CoreText 的进程级注册——WKWebView 在独立进程里不一定能看到后者。
    let customFonts: [ImportedFont]

    /// 阅读位置变化
    var onLocationChange: (Locator) -> Void
    /// 点击正文中间区域（用于呼出/隐藏工具栏）
    var onCenterTap: () -> Void
    /// 需要跳转到的目录项
    var pendingLink: ReadiumShared.Link?

    func makeUIViewController(context: Context) -> ReaderHostController {
        let host = ReaderHostController()
        let coordinator = context.coordinator
        coordinator.host = host
        coordinator.parent = self
        host.configure(
            build: { [weak coordinator] in
                guard let coordinator else { throw ReadiumEngineError.navigatorUnavailable }
                return try coordinator.buildNavigator()
            },
            onAttach: { [weak coordinator] navigator in
                guard let coordinator, let host = coordinator.host else { return }
                host.mount(navigator)
                coordinator.attachObservers(to: navigator)
            }
        )
        return host
    }

    func updateUIViewController(_ controller: ReaderHostController, context: Context) {
        context.coordinator.parent = self
        controller.attachIfNeeded()
        // 只在偏好真的变了时才提交给 Readium。见 `submitPreferencesIfNeeded`。
        context.coordinator.submitPreferencesIfNeeded(on: controller.navigator)
        // 翻页效果不属于 EPUBPreferences，单独切换手势与动画。
        context.coordinator.applyPageTurnBehavior(on: controller.navigator)

        if let link = pendingLink, link != context.coordinator.lastHandledLink {
            context.coordinator.lastHandledLink = link
            let navigator = controller.navigator
            Task { @MainActor in
                await navigator?.go(to: link)
            }
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    static func dismantleUIViewController(_ controller: ReaderHostController, coordinator: Coordinator) {
        coordinator.detachObservers()
    }

    // MARK: - 宿主控制器

    /// 纯容器：负责把导航器加为子控制器；创建失败时展示提示而不是崩溃。
    final class ReaderHostController: UIViewController {
        private(set) var navigator: EPUBNavigatorViewController?
        private var didBuild = false
        private var build: (() throws -> EPUBNavigatorViewController)?
        private var onAttach: ((EPUBNavigatorViewController) -> Void)?

        private let errorLabel = UILabel()

        // 阅读页是沉浸式的：正文铺满整块屏幕，状态栏和 Home 指示条都不占位。
        override var prefersStatusBarHidden: Bool { true }
        override var prefersHomeIndicatorAutoHidden: Bool { true }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .systemBackground
            errorLabel.numberOfLines = 0
            errorLabel.textAlignment = .center
            errorLabel.textColor = .secondaryLabel
            errorLabel.font = .systemFont(ofSize: 15)
            errorLabel.translatesAutoresizingMaskIntoConstraints = false
            errorLabel.isHidden = true
            view.addSubview(errorLabel)
            NSLayoutConstraint.activate([
                errorLabel.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                errorLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 32),
                errorLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -32),
            ])
        }

        func configure(
            build: @escaping () throws -> EPUBNavigatorViewController,
            onAttach: @escaping (EPUBNavigatorViewController) -> Void
        ) {
            guard !didBuild else { return }
            self.build = build
            self.onAttach = onAttach
        }

        func attachIfNeeded() {
            guard !didBuild, let build else { return }
            didBuild = true
            do {
                let navigator = try build()
                self.navigator = navigator
                onAttach?(navigator)
            } catch {
                errorLabel.text = "打开失败\n\(error.localizedDescription)\n\n回到书架后重新打开试试。"
                errorLabel.isHidden = false
                DebugLog.error("Readium 初始化失败: \(error)")
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            attachIfNeeded()
        }

        func mount(_ navigation: EPUBNavigatorViewController) {
            addChild(navigation)
            navigation.view.frame = view.bounds
            navigation.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.addSubview(navigation.view)
            navigation.didMove(toParent: self)
        }
    }

    // MARK: - 代理与手势

    @MainActor
    final class Coordinator: NSObject, EPUBNavigatorDelegate, UIGestureRecognizerDelegate {
        var parent: ReadiumReaderView
        weak var host: ReaderHostController?
        var lastHandledLink: ReadiumShared.Link?

        private var tapToken: InputObservableToken?
        private var directionalAdapter: DirectionalNavigationAdapter?

        /// 仿真翻页：由自己接管横向滑动，Readium 内部的翻页滚动视图只负责
        /// 程序化跳页，不再响应手势。
        private var curlPan: UIPanGestureRecognizer?
        private var pagingScrollView: UIScrollView?
        private var isCurlMode = false
        private var didConfigurePageTurnMode = false
        private var isTurningPage = false
        private var scrollViewLookupTask: Task<Void, Never>?

        /// 上一次真正提交给 Readium 的偏好。
        ///
        /// 以前每次 SwiftUI 重算 body 都会 `submitPreferences`，而 Readium 收到
        /// 偏好后会重新注入 CSS、重新分页、重建当前章节的 WebView——翻页本身就会
        /// 触发一次 body 重算，于是「每翻一页重排一次全书」，读得越久越卡。
        private var submittedPreferences: EPUBPreferences?
        private var pendingPreferenceSubmit: Task<Void, Never>?

        init(parent: ReadiumReaderView) {
            self.parent = parent
        }

        /// 由宿主在布局时调用：构建导航器、挂载子控制器、绑定手势。
        func prepare() {
            host?.attachIfNeeded()
        }

        // MARK: - 全屏：不避让安全区

        /// Readium 默认会把 `window.safeAreaInsets`（刘海、灵动岛、Home 指示条）
        /// 当成上下内容边距。阅读页要的是整屏铺满的沉浸式排版，这里直接返回
        /// `.zero`，正文从屏幕最上沿一直排到最下沿。
        ///
        /// 这个回调优先于 `Configuration.contentInset`，所以下面构建导航器时
        /// 也把边距写成了 0。需要恢复「避开刘海」时，改成返回
        /// `navigator.view.window?.safeAreaInsets` 即可。
        func navigatorContentInset(_ navigator: VisualNavigator) -> UIEdgeInsets? {
            .zero
        }

        /// 构建导航器。只在首次挂载时调用一次。
        func buildNavigator() throws -> EPUBNavigatorViewController {
            let preferences = parent.engine.preferences(from: parent.appearance)
            submittedPreferences = preferences

            // 「原书版式」下不往书里注入任何东西；正常模式把所有已导入字体
            // 都声明出来，这样阅读中切换自定义字体也能立刻生效。
            let fontDeclarations: [AnyHTMLFontFamilyDeclaration] = parent.appearance.publisherStyles
                ? []
                : parent.customFonts.compactMap { font in
                    guard let fileURL = FileURL(url: font.fileURL) else { return nil }
                    return CSSFontFamilyDeclaration(
                        fontFamily: FontFamily(rawValue: font.familyName),
                        fontFaces: [CSSFontFace(file: fileURL, preload: true)]
                    ).eraseToAnyHTMLFontFamilyDeclaration()
                }

            let config = EPUBNavigatorViewController.Configuration(
                preferences: preferences,
                // 全屏阅读：正文不避让安全区，上下边距都是 0。
                // 真正生效的是上面的 `navigatorContentInset(_:)`（它优先于这里的配置），
                // 这里同步成 0，避免以后误以为还有一圈安全区留白。
                contentInset: [
                    .compact: (top: 0, bottom: 0),
                    .regular: (top: 0, bottom: 0),
                ],
                fontFamilyDeclarations: fontDeclarations
            )
            let navigator = try EPUBNavigatorViewController(
                publication: parent.publication,
                initialLocation: parent.initialLocator,
                config: config
            )
            navigator.delegate = self
            return navigator
        }

        /// 偏好变化时才提交，并且对拖动字号 / 行距滑块这类连续变化做 180ms 防抖。
        /// 每次提交都会让 Readium 重排当前章节，滑一下滑块提交几十次是肉眼可见的卡顿。
        func submitPreferencesIfNeeded(on navigator: EPUBNavigatorViewController?) {
            guard let navigator else { return }
            let preferences = parent.engine.preferences(from: parent.appearance)
            guard preferences != submittedPreferences else { return }

            pendingPreferenceSubmit?.cancel()
            pendingPreferenceSubmit = Task { @MainActor [weak self, weak navigator] in
                try? await Task.sleep(nanoseconds: 180_000_000)
                guard !Task.isCancelled, let self, let navigator else { return }
                self.submittedPreferences = preferences
                navigator.submitPreferences(preferences)
            }
        }

        func attachObservers(to navigator: EPUBNavigatorViewController) {
            // 点击：平移模式只负责中间区域呼出工具栏，左右边缘交给
            // DirectionalNavigationAdapter；仿真模式则由这里接管左右边缘。
            tapToken = navigator.addObserver(.tap { [weak self, weak navigator] event in
                guard let self, let navigator else { return false }
                let width = navigator.view.bounds.width
                let ratio = event.location.x / max(width, 1)

                if self.isCurlMode {
                    if ratio < 0.25 {
                        self.turnPage(forward: false, on: navigator)
                        return true
                    }
                    if ratio > 0.75 {
                        self.turnPage(forward: true, on: navigator)
                        return true
                    }
                    self.parent.onCenterTap()
                    return true
                }

                guard ratio > 0.22, ratio < 0.78 else { return false }
                self.parent.onCenterTap()
                return true
            })

            // 平移模式沿用 Readium 自带的边缘点击 / 键盘翻页。
            let policy = DirectionalNavigationAdapter.PointerPolicy(
                types: [.touch],
                edges: .horizontal
            )
            directionalAdapter = DirectionalNavigationAdapter(
                pointerPolicy: policy,
                keyboardPolicy: DirectionalNavigationAdapter.KeyboardPolicy(),
                animatedTransition: true,
                onNavigation: {} // 翻页时不做额外处理，交给 locationDidChange 保存进度
            )

            // 仿真模式下用自己的横向滑动替换 Readium 内部的分页滚动。
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handleCurlPan(_:)))
            pan.cancelsTouchesInView = false
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            pan.isEnabled = false
            navigator.view.addGestureRecognizer(pan)
            curlPan = pan

            // 手势对象是刚创建的，强制重新按当前设置绑定一次。
            didConfigurePageTurnMode = false
            applyPageTurnBehavior(on: navigator)
        }

        /// 根据外观设置切换「平移 / 仿真」两种分页手势。
        /// 不放进 EPUBPreferences：它只影响手势和动画，不需要 Readium 重排。
        func applyPageTurnBehavior(on navigator: EPUBNavigatorViewController?) {
            guard let navigator else { return }
            let curl = parent.appearance.usesPageCurl

            if !didConfigurePageTurnMode || curl != isCurlMode {
                didConfigurePageTurnMode = true
                isCurlMode = curl
                if curl {
                    directionalAdapter?.unbind()
                } else {
                    directionalAdapter?.bind(to: navigator)
                }
            }

            curlPan?.isEnabled = curl
            if pagingScrollView == nil {
                pagingScrollView = findPagingScrollView(in: navigator.view)
            }
            pagingScrollView?.panGestureRecognizer.isEnabled = !curl

            if curl, pagingScrollView == nil {
                schedulePagingScrollViewLookup(on: navigator)
            }
        }

        /// PaginationView 内部的 UIScrollView 要等 Readium 初始化完成后才存在，
        /// 这里短暂重试几次，找到后关掉它的手势（程序化 goForward 仍然可用）。
        private func schedulePagingScrollViewLookup(on navigator: EPUBNavigatorViewController) {
            guard scrollViewLookupTask == nil else { return }
            scrollViewLookupTask = Task { @MainActor [weak self, weak navigator] in
                defer { self?.scrollViewLookupTask = nil }
                for _ in 0..<50 {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    guard !Task.isCancelled, let self, let navigator else { return }
                    if self.pagingScrollView == nil {
                        self.pagingScrollView = self.findPagingScrollView(in: navigator.view)
                    }
                    guard let scroll = self.pagingScrollView else { continue }
                    scroll.panGestureRecognizer.isEnabled = !self.isCurlMode
                    return
                }
            }
        }

        private func findPagingScrollView(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.isPagingEnabled {
                return scroll
            }
            for subview in view.subviews {
                if let found = findPagingScrollView(in: subview) {
                    return found
                }
            }
            return nil
        }

        @objc private func handleCurlPan(_ gesture: UIPanGestureRecognizer) {
            guard isCurlMode, let navigator = host?.navigator else { return }
            guard gesture.state == .ended else { return }
            // 正在选字时不要翻页。
            guard navigator.currentSelection == nil else { return }

            let translation = gesture.translation(in: navigator.view)
            guard abs(translation.x) > 55, abs(translation.y) < abs(translation.x) * 0.8 else {
                return
            }
            turnPage(forward: translation.x < 0, on: navigator)
        }

        private func turnPage(forward: Bool, on navigator: EPUBNavigatorViewController) {
            guard isCurlMode, !isTurningPage else { return }
            isTurningPage = true

            // 先截屏盖住旧页，再让 Readium 无动画地切页，最后把快照卷走。
            let curtain = PageCurlAnimator.overlay(
                of: navigator.view,
                background: parent.appearance.theme.uiBackground
            )
            Task { @MainActor [weak self, weak navigator] in
                guard let self, let navigator else { return }
                defer { self.isTurningPage = false }
                let options = NavigatorGoOptions(animated: false)
                let moved = forward
                    ? await navigator.goForward(options: options)
                    : await navigator.goBackward(options: options)

                // Readium 在切页时会把 isScrollEnabled 设回 true，连带重新打开
                // 滚动视图的 pan；在播放动画前先关掉，避免动画期间又能滑动。
                self.pagingScrollView?.panGestureRecognizer.isEnabled = !self.isCurlMode

                if moved, let curtain {
                    await PageCurlAnimator.animate(overlay: curtain, forward: forward)
                } else {
                    PageCurlAnimator.cancel(curtain)
                }
                self.pagingScrollView?.panGestureRecognizer.isEnabled = !self.isCurlMode
            }
        }

        /// 允许和 WKWebView 自身的滚动手势同时识别：WebView 要保留竖向滚动 /
        /// 文本选择，而仿真翻页只关心横向位移。
        nonisolated func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        func detachObservers() {
            pendingPreferenceSubmit?.cancel()
            pendingPreferenceSubmit = nil
            scrollViewLookupTask?.cancel()
            scrollViewLookupTask = nil
            if let token = tapToken {
                host?.navigator?.removeObserver(token)
                tapToken = nil
            }
            if let pan = curlPan {
                host?.navigator?.view.removeGestureRecognizer(pan)
                curlPan = nil
            }
            directionalAdapter?.unbind()
            directionalAdapter = nil
            pagingScrollView = nil
        }
        func navigator(_ navigator: Navigator, locationDidChange locator: Locator) {
            parent.onLocationChange(locator)
            // 首次加载完成 / 每次翻页后都重新确认一次仿真模式的手势状态，
            // 防止 Readium 在内部切页时把分页滚动视图的 pan 重新打开。
            if let epubNavigator = host?.navigator {
                applyPageTurnBehavior(on: epubNavigator)
            }
        }

        func navigator(_ navigator: Navigator, presentError error: NavigatorError) {
            DebugLog.error("Readium 导航错误: \(error)")
        }

        func navigator(_ navigator: Navigator, didFailToLoadResourceAt href: RelativeURL, withError error: ReadError) {
            DebugLog.error("Readium 资源加载失败 \(href.string): \(error)")
        }
    }
}
