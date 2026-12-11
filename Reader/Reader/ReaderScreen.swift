import SwiftUI
import Combine
import ReadiumShared
import ReadiumNavigator

/// 阅读页。渲染由 Readium 或 Foliate 承担（设置里切换），外面包一层工具栏、目录与外观面板。
///
/// 全屏阅读：进入阅读页后状态栏与 Home 指示条一起隐藏，正文一直排到屏幕边缘；
/// 悬浮工具栏默认显示 3 秒让用户找到返回按钮，之后自动让位，点屏幕中部随时呼出。
struct ReaderScreen: View {

    let bookID: UUID
    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var library: LibraryStore
    @Environment(\.dismiss) private var dismiss

    @State private var book: Book?
    @State private var loadError: String?
    @State private var engineOverride: ReaderEngineKind?
    @State private var fallbackNotice: String?
    @State private var noticeTask: Task<Void, Never>?

    /// 本次打开实际使用的引擎：设置里选的是默认值，大文件回退时临时改成本书的引擎。
    private var engine: ReaderEngineKind { engineOverride ?? settings.readerEngine }

    var body: some View {
        ZStack {
            settings.appearance.theme.background.ignoresSafeArea()

            if let book {
                if engine == .foliate {
                    FoliateReadingContainer(book: book, onClose: { dismiss() }) { message in
                        fallbackNotice = message
                        engineOverride = .readium
                        scheduleNoticeDismiss()
                    }
                } else {
                    ReadiumReadingContainer(book: book, onClose: { dismiss() })
                }
            } else if let loadError {
                ReaderErrorView(message: loadError, onClose: { dismiss() })
            } else {
                ProgressView()
            }

            if let fallbackNotice {
                VStack {
                    GlassToast(text: fallbackNotice)
                        .padding(.top, 56)
                    Spacer()
                }
                .transition(.opacity)
            }
        }
        .task {
            await load()
        }
        .preferredColorScheme(settings.appearance.theme == .dark ? .dark : .light)
        // 全屏阅读：状态栏与 Home 指示条不再占位，正文拥有整块屏幕。
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onDisappear {
            noticeTask?.cancel()
            noticeTask = nil
        }
    }

    private func scheduleNoticeDismiss() {
        noticeTask?.cancel()
        noticeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) { fallbackNotice = nil }
        }
    }

    private func load() async {
        guard book == nil, loadError == nil else { return }
        guard var found = library.book(id: bookID) else {
            loadError = "这本书已不在书库中"
            return
        }
        guard FileManager.default.fileExists(atPath: found.fileURL.path) else {
            loadError = "书籍文件丢失，可能已被清理"
            return
        }
        found.lastOpenedAt = Date()
        library.update(found)
        book = found
    }
}

// MARK: - Readium 版阅读容器

private struct ReadiumReadingContainer: View {

    let book: Book
    let onClose: () -> Void

    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var fontLibrary: FontLibrary
    @Environment(\.scenePhase) private var scenePhase

    @State private var engine = ReadiumEngine()
    @State private var publication: Publication?
    @State private var error: String?
    @State private var initialLocator: Locator?
    @State private var showChrome = true
    @State private var showTOC = false
    @State private var showAppearance = false
    @State private var toc: [TOCEntry] = []
    @State private var pendingLink: ReadiumShared.Link?

    /// 工具栏状态单独放一个对象：容器只持有、不订阅，
    /// 翻页时只有工具栏重算，整个阅读容器（以及 Readium 的
    /// `updateUIViewController`）不会被牵连。
    @State private var chrome: ReaderChromeModel
    /// 阅读进度防抖落盘，见 `ReaderProgressWriter`。
    @State private var progressWriter = ReaderProgressWriter()
    @State private var chromeAutoHideTask: Task<Void, Never>?

    init(book: Book, onClose: @escaping () -> Void) {
        self.book = book
        self.onClose = onClose
        _chrome = State(initialValue: ReaderChromeModel(progress: book.progress, title: book.title))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if let publication {
                GeometryReader { proxy in
                    ReadiumReaderView(
                        publication: publication,
                        engine: engine,
                        appearance: settings.appearance,
                        initialLocator: initialLocator,
                        customFonts: fontLibrary.fonts,
                        onLocationChange: { locator in
                            handleLocation(locator)
                        },
                        onCenterTap: { toggleChrome() },
                        pendingLink: pendingLink
                    )
                    .padding(.top, verticalMargin(settings.appearance.topMargin, for: proxy.size.height))
                    .padding(.bottom, verticalMargin(settings.appearance.bottomMargin, for: proxy.size.height))
                }
                .ignoresSafeArea()
            } else if let error {
                ReaderErrorView(message: error, onClose: onClose)
            } else {
                ProgressView().tint(settings.appearance.theme.foreground)
            }

            if showChrome, publication != nil {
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
            await open()
        }
        .onDisappear {
            // 离开阅读页：收起定时器，把最后一页的位置补写掉，并释放这本书的解析结果。
            chromeAutoHideTask?.cancel()
            chromeAutoHideTask = nil
            progressWriter.flush()
            engine.evict(bookID: book.id)
        }
        .onChange(of: scenePhase) { phase in
            // 退到后台 / 被来电等打断时先落盘，回来还能接着读。
            if phase != .active { progressWriter.flush() }
        }
        .sheet(isPresented: $showTOC) {
            TOCSheet(entries: toc, selectedID: nil) { entry in
                if let link = entry.link { pendingLink = link }
                showTOC = false
            }
        }
        .sheet(isPresented: $showAppearance) {
            AppearanceSheet(appearance: $settings.appearance)
        }
        .onChange(of: showTOC) { showing in
            // 面板关掉后把工具栏再亮一会儿，方便连续调节。
            if !showing { showChromeBriefly() }
        }
        .onChange(of: showAppearance) { showing in
            if !showing { showChromeBriefly() }
        }
    }

    private func open() async {
        do {
            let opened = try await engine.open(book: book)
            toc = await engine.tableOfContents(for: opened)
            initialLocator = engine.restoreLocator(for: book)
            progressWriter.bind(engine: engine, library: library, bookID: book.id)
            publication = opened
            scheduleChromeAutoHide()
        } catch {
            self.error = "打不开这本书：\(error.localizedDescription)\n\n文件可能已损坏，或者不是标准的 EPUB。"
        }
    }

    private func handleLocation(_ locator: Locator) {
        let total = locator.locations.totalProgression ?? chrome.progress
        // 滚动阅读时位置回调很密，进度条按 1% 粒度刷新就够了，
        // 不必每次都让工具栏重算一遍。
        if abs(total - chrome.progress) >= 0.005 || total >= 0.999 {
            chrome.progress = total
        }
        if let title = locator.title, !title.isEmpty, title != chrome.title {
            chrome.title = title
        }
        // 翻页会连续触发，这里只记录，真正写库交给防抖。
        progressWriter.record(locator, progress: total)
    }

    /// 上下边距直接做在 Readium 视图的外层。相比 `navigatorContentInset`，
    /// 它不需要等 Readium 内部重新布局，拖滑块时能立即看到变化。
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

    /// 工具栏停留 3 秒后自动收起，把屏幕还给正文。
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

// MARK: - 阅读状态

/// 工具栏要随翻页刷新的那点状态。
///
/// 刻意做成独立对象：`ReadiumReadingContainer` 用 `@State` 持有它但不订阅，
/// 所以翻页只会让工具栏重算，不会连带重算整个阅读容器。
@MainActor
final class ReaderChromeModel: ObservableObject {

    @Published var progress: Double
    @Published var title: String

    init(progress: Double, title: String) {
        self.progress = progress
        self.title = title
    }
}

/// 阅读进度的防抖写入。
///
/// 每翻一页 Readium 都会回调一次位置变化。以前这里立刻 `library.update`：
/// 每次翻页都要把整份书库索引重新编码写盘，还会让 `books` 这个
/// `@Published` 数组变化一次（书架在阅读页背后，仍然会跟着重算一遍）。
/// 连续读一小时就是成百上千次，越读越卡。
///
/// 现在改成「停手 1.2 秒后再写」：连续翻页期间一次都不写，
/// 离开阅读页、退到后台时再补一次，进度不会丢。
@MainActor
final class ReaderProgressWriter {

    private var engine: ReadiumEngine?
    private var library: LibraryStore?
    private var bookID: UUID?

    private var locator: Locator?
    private var progress: Double = 0
    private var pendingSave: Task<Void, Never>?

    func bind(engine: ReadiumEngine, library: LibraryStore, bookID: UUID) {
        self.engine = engine
        self.library = library
        self.bookID = bookID
    }

    func record(_ locator: Locator, progress: Double) {
        self.locator = locator
        self.progress = progress
        pendingSave?.cancel()
        pendingSave = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            self?.save()
        }
    }

    /// 离开阅读页 / 退到后台时立即落盘。
    func flush() {
        pendingSave?.cancel()
        pendingSave = nil
        save()
    }

    private func save() {
        guard
            let engine,
            let library,
            let bookID,
            let locator,
            var book = library.book(id: bookID)
        else { return }

        book.progress = progress
        book.readiumLocatorJSON = engine.encode(locator: locator)
        if progress >= 0.995 { book.finishedAt = Date() }
        library.update(book)
    }
}

// MARK: - 通用 UI 组件

/// 阅读器顶部/底部工具栏，改成悬浮的液态玻璃胶囊，正文会从玻璃后面透出来。
struct ReaderChrome: View {
    @ObservedObject var model: ReaderChromeModel
    let bookTitle: String
    let onBack: () -> Void
    let onTOC: () -> Void
    let onAppearance: () -> Void

    @EnvironmentObject private var settings: SettingsStore

    private var foreground: SwiftUI.Color { settings.appearance.theme.foreground }

    private var progressText: String {
        "\(Int(model.progress * 100))%"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                GlassIconButton(systemImage: "chevron.left", action: onBack)

                VStack(spacing: 1) {
                    Text(model.title)
                        .appFont(13, weight: .semibold)
                        .lineLimit(1)
                    Text(bookTitle)
                        .appFont(11)
                        .opacity(0.55)
                        .lineLimit(1)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity)
                .liquidGlassCapsule(elevation: .medium)

                GlassIconButton(systemImage: "textformat.size", action: onAppearance)
            }
            .padding(.horizontal, 14)

            Spacer(minLength: 0)

            VStack(spacing: 9) {
                HStack(spacing: 12) {
                    Button(action: onTOC) {
                        HStack(spacing: 5) {
                            Image(systemName: "list.bullet")
                                .font(.system(size: 12, weight: .semibold))
                            Text("目录")
                                .appFont(13, weight: .medium)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 0)

                    Text(progressText)
                        .appFont(12)
                        .opacity(0.65)
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(foreground.opacity(0.12))
                        Capsule()
                            .fill(foreground.opacity(0.55))
                            .frame(width: max(4, geo.size.width * model.progress))
                    }
                }
                .frame(height: 4)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .liquidGlass(cornerRadius: 26, elevation: .high)
            .padding(.horizontal, 14)
            .padding(.bottom, 6)
        }
        .padding(.top, 4)
        .foregroundStyle(foreground)
    }
}

struct ReaderErrorView: View {
    let message: String
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "book.closed")
                .font(.system(size: 40))
                .opacity(0.35)
            Text(message)
                .appFont(16)
                .multilineTextAlignment(.center)
                .opacity(0.75)
            Button("返回书架", action: onClose)
                .buttonStyle(.borderedProminent)
        }
        .padding(36)
    }
}

/// 目录面板
///
/// TOCEntry 是扁平结构，只带 `level`。这里按 level 还原成树，再只渲染
/// 「已展开节点」的可见行——比直接铺平所有层级更接近纸质书的目录结构。
struct TOCSheet: View {
    let entries: [TOCEntry]
    let selectedID: String?
    let onSelect: (TOCEntry) -> Void

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var settings: SettingsStore
    @State private var expandedIDs: Set<String> = []
    @State private var didPrepareExpansion = false

    var body: some View {
        NavigationStack {
            ZStack {
                GlassBackdrop(theme: settings.appearance.theme, animated: false)

                Group {
                    if entries.isEmpty {
                        Text("这本书没有提供目录")
                            .foregroundStyle(.secondary)
                    } else {
                        List(visibleRows) { row in
                            TOCRow(
                                node: row.node,
                                depth: row.depth,
                                selected: row.node.id == selectedID,
                                expanded: expandedIDs.contains(row.node.id),
                                onToggle: { toggle(row.node.id) },
                                onSelect: {
                                    onSelect(row.node.entry)
                                    dismiss()
                                }
                            )
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 4, leading: 18, bottom: 4, trailing: 18))
                        }
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                    }
                }
            }
            .navigationTitle("目录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .glassSheetBackground()
        .onAppear {
            guard !didPrepareExpansion else { return }
            didPrepareExpansion = true
            // 默认展开第一层，避免带有「部 / 卷」层级的大目录一打开只剩几个标题。
            expandedIDs = Set(tocTree.filter { !$0.children.isEmpty }.map(\.id))
        }
    }

    // MARK: - 树结构

    private var tocTree: [TOCNode] {
        var roots: [TOCNodeBuilder] = []
        var stack: [TOCNodeBuilder] = []

        for entry in entries {
            let node = TOCNodeBuilder(entry)
            // 回到正确的父级：level 可能跳级，用「栈顶 level < 当前 level」判断。
            while let last = stack.last, last.entry.level >= entry.level {
                stack.removeLast()
            }
            if let parent = stack.last {
                parent.children.append(node)
            } else {
                roots.append(node)
            }
            stack.append(node)
        }

        func build(_ builders: [TOCNodeBuilder]) -> [TOCNode] {
            builders.map { TOCNode(entry: $0.entry, children: build($0.children)) }
        }
        return build(roots)
    }

    /// 当前应该显示的行，子节点只有在父节点展开时才出现。
    private var visibleRows: [TOCVisibleRow] {
        var rows: [TOCVisibleRow] = []

        func append(_ nodes: [TOCNode], depth: Int) {
            for node in nodes {
                rows.append(TOCVisibleRow(node: node, depth: depth))
                guard expandedIDs.contains(node.id) else { continue }
                append(node.children, depth: depth + 1)
            }
        }

        append(tocTree, depth: 0)
        return rows
    }

    private func toggle(_ id: String) {
        withAnimation(.easeInOut(duration: 0.18)) {
            if expandedIDs.contains(id) {
                expandedIDs.remove(id)
            } else {
                expandedIDs.insert(id)
            }
        }
    }
}

private struct TOCRow: View {
    let node: TOCNode
    let depth: Int
    let selected: Bool
    let expanded: Bool
    let onToggle: () -> Void
    let onSelect: () -> Void

    private var hasChildren: Bool { !node.children.isEmpty }

    var body: some View {
        HStack(spacing: 8) {
            if hasChildren {
                Button(action: onToggle) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 30)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "折叠" : "展开")
            } else {
                // 没有子项也留出同样宽度的空位，让同级标题左对齐。
                Color.clear.frame(width: 20, height: 30)
            }

            Button(action: onSelect) {
                HStack(spacing: 8) {
                    Text(node.entry.title)
                        .appFont(depth == 0 ? 17 : 16)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "smallcircle.filled.circle")
                            .foregroundStyle(.tint)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, CGFloat(depth) * 14)
    }
}

private final class TOCNodeBuilder {
    let entry: TOCEntry
    var children: [TOCNodeBuilder] = []

    init(_ entry: TOCEntry) {
        self.entry = entry
    }
}

private struct TOCNode: Identifiable {
    let entry: TOCEntry
    let children: [TOCNode]

    var id: String { entry.id }
}

private struct TOCVisibleRow: Identifiable {
    let node: TOCNode
    let depth: Int

    var id: String { node.id }
}

/// 外观设置面板：字号、行距、主题、字体、边距、翻页方式
struct AppearanceSheet: View {
    @Binding var appearance: AppearanceSettings

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            AppearanceSheetContent(appearance: $appearance)
                .navigationTitle("阅读设置")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        .presentationDetents([.medium, .large])
        .glassSheetBackground()
    }
}

/// 外观设置的具体表单。阅读器弹窗与设置页共用，统一使用玻璃卡片。
struct AppearanceSheetContent: View {
    @Binding var appearance: AppearanceSettings
    @EnvironmentObject private var fontLibrary: FontLibrary

    var body: some View {
        ZStack {
            GlassBackdrop(theme: appearance.theme, animated: false)

            ScrollView {
                VStack(spacing: 22) {
                    themeSection
                    typographySection
                    marginSection
                    fontSection
                    pageTurnSection
                    optionsSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 32)
            }
            .scrollIndicators(.hidden)
        }
    }

    private var themeSection: some View {
        GlassSection("主题") {
            GlassRow(showsDivider: false) {
                Picker("主题", selection: $appearance.theme) {
                    ForEach(AppearanceSettings.ThemeKind.allCases) { theme in
                        Text(theme.title).tag(theme)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
    }

    private var typographySection: some View {
        GlassSection("字号与排版") {
            GlassRow {
                Stepper(value: $appearance.fontSize, in: 12...32, step: 1) {
                    HStack {
                        Text("字号")
                            .appFont(15)
                        Spacer()
                        Text("\(Int(appearance.fontSize)) pt")
                            .appFont(15)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            sliderRow(
                title: "行距",
                value: $appearance.lineHeight,
                range: 1.2...2.4,
                step: 0.05,
                text: String(format: "%.2f", appearance.lineHeight)
            )

            sliderRow(
                title: "段间距",
                value: $appearance.paragraphSpacing,
                range: 0...1.5,
                step: 0.05,
                text: String(format: "%.2f em", appearance.paragraphSpacing),
                showsDivider: false
            )
        }
    }

    private var marginSection: some View {
        GlassSection(
            "页边距",
            footer: "上 / 下边距按屏幕高度计算，左右边距按屏幕宽度计算。打开「使用书籍自带排版」时这些边距不生效。"
        ) {
            sliderRow(
                title: "上边距",
                value: $appearance.topMargin,
                range: 0...0.2,
                step: 0.01,
                text: "\(Int((appearance.topMargin * 100).rounded()))%"
            )

            sliderRow(
                title: "下边距",
                value: $appearance.bottomMargin,
                range: 0...0.2,
                step: 0.01,
                text: "\(Int((appearance.bottomMargin * 100).rounded()))%"
            )

            sliderRow(
                title: "左右边距",
                value: $appearance.pageMargin,
                range: 0...0.2,
                step: 0.01,
                text: "\(Int((appearance.pageMargin * 100).rounded()))%",
                showsDivider: false
            )
        }
    }

    private var fontSection: some View {
        GlassSection("字体") {
            GlassRow {
                HStack(spacing: 8) {
                    Text("字体")
                        .appFont(15)
                    Spacer(minLength: 0)
                    Picker("字体", selection: $appearance.fontFamily) {
                        ForEach(readingFontChoices.indices, id: \.self) { index in
                            let choice = readingFontChoices[index]
                            Text(choice.name).tag(choice.id)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
            }

            GlassRow(showsDivider: false) {
                NavigationLink {
                    FontManagementScreen()
                } label: {
                    HStack(spacing: 8) {
                        Text("字体管理")
                            .appFont(15)
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                        Text("导入 / 管理")
                            .appFont(14)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var readingFontChoices: [(id: String?, name: String)] {
        var choices = AppearanceSettings.fontChoices
        let existing = Set(choices.compactMap { $0.id })
        for font in fontLibrary.fonts where !existing.contains(font.familyName) {
            choices.append((font.familyName, font.displayName))
        }
        return choices
    }

    private var pageTurnSection: some View {
        GlassSection(
            "翻页",
            footer: "「仿真」会模拟纸张卷起的立体效果；滚动阅读没有翻页动作，此效果不生效。仿真翻页由截图 + Core Animation 实现，两套阅读引擎表现一致。"
        ) {
            GlassRow {
                Toggle("滚动阅读（不分页）", isOn: $appearance.isScrolling)
                    .appFont(15)
                    .tint(.accentColor)
            }

            GlassRow(showsDivider: false) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("翻页效果")
                            .appFont(15)
                        Spacer()
                        Text(appearance.pageTurnStyle.title)
                            .appFont(14)
                            .foregroundStyle(.secondary)
                    }

                    Picker("翻页效果", selection: $appearance.pageTurnStyle) {
                        ForEach(AppearanceSettings.PageTurnStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(appearance.isScrolling)
                    .opacity(appearance.isScrolling ? 0.45 : 1)
                }
            }
        }
    }

    private var optionsSection: some View {
        GlassSection(
            "排版选项",
            footer: "打开「自带排版」后，正文只使用书里的字体、字号、行距、颜色和边距，上面的主题、字号、行距、字体与页边距都不再生效（夜间阅读请关闭）。分页模式仍会按屏幕宽度重新断页。固定版式 EPUB 不受这些设置影响。"
        ) {
            GlassRow {
                Toggle("使用书籍自带排版", isOn: $appearance.publisherStyles)
                    .appFont(15)
                    .tint(.accentColor)
            }
            GlassRow(showsDivider: false) {
                Toggle("两端对齐", isOn: $appearance.justify)
                    .appFont(15)
                    .tint(.accentColor)
            }
        }
    }

    private func sliderRow(
        title: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        text: String,
        showsDivider: Bool = true
    ) -> some View {
        GlassRow(showsDivider: showsDivider) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(title)
                        .appFont(15)
                    Spacer()
                    Text(text)
                        .appFont(15)
                        .foregroundStyle(.secondary)
                }
                Slider(value: value, in: range, step: step)
            }
        }
    }
}

// MARK: - 工具

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
