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
    final class Coordinator: NSObject, EPUBNavigatorDelegate {
        var parent: ReadiumReaderView
        weak var host: ReaderHostController?
        var lastHandledLink: ReadiumShared.Link?

        private var tapToken: InputObservableToken?
        private var directionalAdapter: DirectionalNavigationAdapter?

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

            let config = EPUBNavigatorViewController.Configuration(
                preferences: preferences,
                // 全屏阅读：正文不避让安全区，上下边距都是 0。
                // 真正生效的是上面的 `navigatorContentInset(_:)`（它优先于这里的配置），
                // 这里同步成 0，避免以后误以为还有一圈安全区留白。
                contentInset: [
                    .compact: (top: 0, bottom: 0),
                    .regular: (top: 0, bottom: 0),
                ]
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
            // 1. 左右边缘点击 / 键盘方向键翻页。
            //    新版 API 是在初始化时把 navigator 传进去，再 bind 一次。
            let policy = DirectionalNavigationAdapter.PointerPolicy(
                types: [.touch],
                edges: .horizontal
            )
            let adapter = DirectionalNavigationAdapter(
                pointerPolicy: policy,
                keyboardPolicy: DirectionalNavigationAdapter.KeyboardPolicy(),
                animatedTransition: true,
                onNavigation: {} // 翻页时不做额外处理，交给 locationDidChange 保存进度
            )
            adapter.bind(to: navigator)
            directionalAdapter = adapter

            // 2. 中间区域点击 → 通知 SwiftUI 切换工具栏。
            //    tap 观察者收到的是 PointerEvent，坐标在 event.location 上。
            tapToken = navigator.addObserver(.tap { [weak self, weak navigator] event in
                guard let self, let navigator else { return false }
                let width = navigator.view.bounds.width
                let ratio = event.location.x / max(width, 1)
                guard ratio > 0.22, ratio < 0.78 else { return false }
                self.parent.onCenterTap()
                return true
            })
        }

        func detachObservers() {
            pendingPreferenceSubmit?.cancel()
            pendingPreferenceSubmit = nil
            if let token = tapToken {
                host?.navigator?.removeObserver(token)
                tapToken = nil
            }
            directionalAdapter = nil
        }
        func navigator(_ navigator: Navigator, locationDidChange locator: Locator) {
            parent.onLocationChange(locator)
        }

        func navigator(_ navigator: Navigator, presentError error: NavigatorError) {
            DebugLog.error("Readium 导航错误: \(error)")
        }

        func navigator(_ navigator: Navigator, didFailToLoadResourceAt href: RelativeURL, withError error: ReadError) {
            DebugLog.error("Readium 资源加载失败 \(href.string): \(error)")
        }
    }
}
