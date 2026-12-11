import SwiftUI
import UIKit

/// Foliate 版阅读页：外壳（工具栏 / 目录 / 外观面板）与 Readium 版保持一致，
/// 渲染换成 `FoliateSession` 里的 WKWebView。
struct FoliateReadingContainer: View {

    let book: Book
    let onClose: () -> Void
    /// 交回上层切回 Readium（大文件回退、渲染进程崩溃）。
    let onFallback: (String) -> Void

    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var fontLibrary: FontLibrary
    @Environment(\.scenePhase) private var scenePhase

    @State private var session: FoliateSession?
    @State private var errorMessage: String?
    @State private var showChrome = true
    @State private var showTOC = false
    @State private var showAppearance = false
    @State private var toc: [TOCEntry] = []
    @State private var chrome: ReaderChromeModel
    @State private var progressWriter = FoliateProgressWriter()
    @State private var chromeAutoHideTask: Task<Void, Never>?
    @State private var viewport: CGSize = .zero
    @State private var didStart = false
    /// 仿真翻页动画进行中：忽略重复的点击/滑动，避免一次手势翻两页。
    @State private var isTurning = false

    init(book: Book, onClose: @escaping () -> Void, onFallback: @escaping (String) -> Void) {
        self.book = book
        self.onClose = onClose
        self.onFallback = onFallback
        _chrome = State(initialValue: ReaderChromeModel(progress: book.progress, title: book.title))
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .bottom) {
                settings.appearance.theme.background.ignoresSafeArea()

                if let session {
                    FoliateReaderView(session: session)
                        .padding(.horizontal, horizontalMargin(for: proxy.size.width))
                        .padding(.top, verticalMargin(settings.appearance.topMargin, for: proxy.size.height))
                        .padding(.bottom, verticalMargin(settings.appearance.bottomMargin, for: proxy.size.height))
                        .ignoresSafeArea()
                }

                if let errorMessage {
                    FoliateErrorView(
                        message: errorMessage,
                        onRetry: { retry() },
                        onFallback: { onFallback(errorMessage) },
                        onClose: onClose
                    )
                } else if session == nil {
                    ProgressView().tint(settings.appearance.theme.foreground)
                }

                if showChrome, session != nil, errorMessage == nil {
                    ReaderChrome(
                        model: chrome,
                        bookTitle: book.title,
                        onBack: onClose,
                        onTOC: {
                            showChrome = false
                            showTOC = true
                        },
                        onAppearance: {
                            showChrome = false
                            showAppearance = true
                        }
                    )
                    .transition(.opacity)
                }
            }
            .task {
                viewport = proxy.size
                await openIfNeeded()
            }
            .onChange(of: proxy.size) { newValue in
                viewport = newValue
                session?.scheduleAppearance(settings.appearance, viewport: newValue)
            }
            .onChange(of: settings.appearance) { newValue in
                session?.scheduleAppearance(newValue, viewport: proxy.size)
            }
            .onChange(of: fontLibrary.fonts) { newValue in
                session?.updateCustomFonts(newValue, viewport: proxy.size)
            }
        }
        .onDisappear {
            chromeAutoHideTask?.cancel()
            chromeAutoHideTask = nil
            progressWriter.flush()
            session?.close()
            session = nil
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { progressWriter.flush() }
        }
        .sheet(isPresented: $showTOC) {
            TOCSheet(entries: toc, selectedID: nil) { entry in
                if !entry.href.isEmpty { session?.go(to: entry.href) }
                showTOC = false
            }
        }
        .sheet(isPresented: $showAppearance) {
            AppearanceSheet(appearance: $settings.appearance)
        }
        .onChange(of: showTOC) { showing in
            if !showing { showChromeBriefly() }
        }
        .onChange(of: showAppearance) { showing in
            if !showing { showChromeBriefly() }
        }
    }

    // MARK: - 打开

    @MainActor
    private func openIfNeeded() async {
        guard !didStart else { return }
        didStart = true

        let size = viewport.width > 1 ? viewport : CGSize(width: 390, height: 844)
        let session = FoliateSession(
            book: book,
            appearance: settings.appearance,
            customFonts: fontLibrary.fonts
        )
        session.onLocation = { location in handleLocation(location) }
        session.onCenterTap = { toggleChrome() }
        session.onExternalLink = { url in UIApplication.shared.open(url) }
        session.onPageTurn = { direction in handlePageTurn(direction) }
        session.onError = { message in DebugLog.error("foliate: \(message)") }
        session.onFatalError = { message in
            onFallback("\(message)，已切回 Readium")
        }
        self.session = session
        progressWriter.bind(library: library, bookID: book.id)

        do {
            try await session.prepare()
            let result = try await session.open(
                restore: FoliateStoredLocation.decode(book.foliateLocationJSON),
                viewport: size
            )
            toc = result.toc
            scheduleChromeAutoHide()
        } catch {
            handleOpenFailure(error)
        }
    }

    @MainActor
    private func handleOpenFailure(_ error: Error) {
        if let foliateError = error as? FoliateError,
           case let .openFailed(code, message) = foliateError,
           code == "section_too_large" {
            onFallback(message)
            return
        }
        errorMessage = error.localizedDescription
    }

    @MainActor
    private func retry() {
        session?.close()
        session = nil
        errorMessage = nil
        didStart = false
        Task { await openIfNeeded() }
    }

    // MARK: - 状态

    private func handleLocation(_ location: FoliateLocation) {
        let total = min(max(location.fraction, 0), 1)
        if abs(total - chrome.progress) >= 0.005 || total >= 0.999 {
            chrome.progress = total
        }
        if let label = location.tocLabel?.trimmed.nonEmpty, label != chrome.title {
            chrome.title = label
        }
        progressWriter.record(location)
    }

    /// 仿真翻页：先盖住当前页面，再让 WebView 瞬时翻页，最后把快照卷走。
    /// 非仿真模式通常不会走到这里（shell.js 会自己翻页）；只有设置刚切换、
    /// JS 还没收到新布局时才会兜底。
    @MainActor
    private func handlePageTurn(_ direction: Int) {
        guard let session else { return }
        guard settings.appearance.usesPageCurl else {
            Task { _ = await session.turnPage(direction) }
            return
        }
        guard !isTurning else { return }
        isTurning = true

        Task { @MainActor in
            defer { isTurning = false }
            let curtain = PageCurlAnimator.overlay(
                of: session.webView,
                background: settings.appearance.theme.uiBackground
            )
            let moved = await session.turnPage(direction)
            if moved, let curtain {
                await PageCurlAnimator.animate(overlay: curtain, forward: direction > 0)
            } else {
                PageCurlAnimator.cancel(curtain)
            }
        }
    }

    /// 页边距直接做在 WebView 的外层，不写进书的 CSS——保持「原书版式」零注入。
    private func horizontalMargin(for width: CGFloat) -> CGFloat {
        guard !settings.appearance.publisherStyles else { return 0 }
        return max(0, min(settings.appearance.pageMargin, 0.2) * width)
    }

    private func verticalMargin(_ value: Double, for height: CGFloat) -> CGFloat {
        guard !settings.appearance.publisherStyles else { return 0 }
        return max(0, min(value, 0.3)) * height
    }

    // MARK: - 工具栏

    private func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.22)) { showChrome.toggle() }
        if showChrome {
            scheduleChromeAutoHide()
        } else {
            chromeAutoHideTask?.cancel()
        }
    }

    private func scheduleChromeAutoHide() {
        chromeAutoHideTask?.cancel()
        guard showChrome else { return }
        chromeAutoHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, showChrome else { return }
            withAnimation(.easeInOut(duration: 0.3)) { showChrome = false }
        }
    }

    private func showChromeBriefly() {
        withAnimation(.easeInOut(duration: 0.22)) { showChrome = true }
        scheduleChromeAutoHide()
    }
}

// MARK: - 进度落盘

/// Foliate 位置的防抖落盘，和 Readium 的 `ReaderProgressWriter` 同节奏：
/// 连续翻页期间不写盘，停手 1.2 秒 / 离开阅读页 / 退到后台时再写。
@MainActor
final class FoliateProgressWriter {

    private var library: LibraryStore?
    private var bookID: UUID?
    private var location: FoliateLocation?
    private var pendingSave: Task<Void, Never>?

    func bind(library: LibraryStore, bookID: UUID) {
        self.library = library
        self.bookID = bookID
    }

    func record(_ location: FoliateLocation) {
        self.location = location
        pendingSave?.cancel()
        pendingSave = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    func flush() {
        pendingSave?.cancel()
        pendingSave = nil
        save()
    }

    private func save() {
        guard
            let library,
            let bookID,
            let location,
            var book = library.book(id: bookID)
        else { return }

        book.progress = min(max(location.fraction, 0), 1)
        book.foliateLocationJSON = FoliateStoredLocation(cfi: location.cfi, fraction: location.fraction).jsonString
        if book.progress >= 0.995 { book.finishedAt = Date() }
        library.update(book)
    }
}

// MARK: - 错误页

struct FoliateErrorView: View {
    let message: String
    let onRetry: () -> Void
    let onFallback: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 34))
                .opacity(0.5)
            Text(message)
                .font(.callout)
                .multilineTextAlignment(.center)
                .opacity(0.8)
            HStack(spacing: 12) {
                Button("重试", action: onRetry)
                    .buttonStyle(.bordered)
                Button("改用 Readium 打开", action: onFallback)
                    .buttonStyle(.borderedProminent)
            }
            Button("返回书架", action: onClose)
                .font(.footnote)
                .opacity(0.7)
        }
        .padding(32)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(24)
    }
}
