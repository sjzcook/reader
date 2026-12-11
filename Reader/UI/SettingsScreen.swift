import SwiftUI

/// 设置页：外观、存储与关于。整体采用液态玻璃卡片布局。
struct SettingsScreen: View {

    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var fontLibrary: FontLibrary
    @Environment(\.dismiss) private var dismiss

    @State private var showClearConfirm = false

    var body: some View {
        NavigationStack {
            ZStack {
                GlassBackdrop(theme: settings.appearance.theme, animated: false)

                ScrollView {
                    VStack(spacing: 24) {
                        readingSection
                        fontSection
                        engineSection
                        storageSection
                        aboutSection
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 36)
                }
                .scrollIndicators(.hidden)
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .appFont(15, weight: .semibold)
                }
            }
            .confirmationDialog("清空书库？", isPresented: $showClearConfirm, titleVisibility: .visible) {
                Button("清空全部书籍", role: .destructive) {
                    library.books.forEach(library.remove)
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("所有书籍文件与阅读进度都会被删除，操作无法撤销。")
            }
        }
    }

    // MARK: - 阅读

    private var readingSection: some View {
        GlassSection(
            "阅读",
            footer: "「仿真」会模拟纸张卷起的立体效果；打开「滚动阅读」后没有翻页动作，此效果不生效。更多排版选项见「外观与排版」。"
        ) {
            GlassRow {
                Toggle(isOn: $settings.openAfterImport) {
                    Text("导入后自动打开")
                        .appFont(15)
                }
                .tint(.accentColor)
            }

            GlassRow {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("翻页效果")
                            .appFont(15)
                        Spacer()
                        Text(settings.appearance.pageTurnStyle.title)
                            .appFont(14)
                            .foregroundStyle(.secondary)
                    }

                    Picker("翻页效果", selection: $settings.appearance.pageTurnStyle) {
                        ForEach(AppearanceSettings.PageTurnStyle.allCases) { style in
                            Text(style.title).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .disabled(settings.appearance.isScrolling)
                    .opacity(settings.appearance.isScrolling ? 0.45 : 1)
                }
            }

            GlassRow(showsDivider: false) {
                NavigationLink {
                    AppearanceSettingsScreen()
                } label: {
                    HStack(spacing: 8) {
                        Text("外观与排版")
                            .appFont(15)
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                        Text("\(Int(settings.appearance.fontSize))pt · \(settings.appearance.theme.title)")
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

    // MARK: - 字体

    private var fontSection: some View {
        GlassSection(
            "字体",
            footer: "全局字体用于书架、设置、工具栏等软件界面；阅读字体只作用于书里的正文。支持导入 .ttf / .otf / .ttc 字体文件。"
        ) {
            GlassRow(showsDivider: false) {
                NavigationLink {
                    FontManagementScreen()
                } label: {
                    HStack(spacing: 8) {
                        Text("字体管理")
                            .appFont(15)
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                        Text("\(globalFontLabel) · \(readingFontLabel)")
                            .appFont(14)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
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

    private var globalFontLabel: String {
        guard let name = settings.globalFontName else { return "系统默认" }
        return fontLibrary.font(postScriptName: name)?.displayName ?? "已设置"
    }

    private var readingFontLabel: String {
        guard let name = settings.appearance.fontFamily else { return "原书字体" }
        if let custom = fontLibrary.font(familyName: name) {
            return custom.displayName
        }
        return AppearanceSettings.fontChoices.first { $0.id == name }?.name ?? name
    }

    // MARK: - 阅读引擎

    private var engineSection: some View {
        GlassSection(
            "阅读引擎",
            footer: "切换后下次打开书籍生效。Foliate 把书放进网页里渲染，按需读取压缩包，大文件更省内存；单章过大或渲染进程被系统回收时会自动切回 Readium。"
        ) {
            GlassRow {
                Picker("渲染引擎", selection: $settings.readerEngine) {
                    ForEach(ReaderEngineKind.allCases) { kind in
                        Text(kind.title).tag(kind)
                    }
                }
                .pickerStyle(.segmented)
            }

            GlassRow(showsDivider: false) {
                Text(settings.readerEngine.detail)
                    .appFont(12)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 存储

    private var storageSection: some View {
        GlassSection("存储", footer: storageFooter) {
            GlassRow {
                LabeledContent("书籍数量") {
                    Text("\(library.books.count) 本").foregroundStyle(.secondary)
                }
                .appFont(15)
            }

            GlassRow {
                LabeledContent("占用空间") {
                    Text(formattedSize).foregroundStyle(.secondary)
                }
                .appFont(15)
            }

            GlassRow {
                LabeledContent("分享导入") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(sharedContainerAvailable ? Color.green : Color.orange)
                            .frame(width: 7, height: 7)
                        Text(sharedContainerAvailable ? "可用" : "不可用")
                            .foregroundStyle(.secondary)
                    }
                }
                .appFont(15)
            }

            GlassRow(showsDivider: false) {
                Button(role: .destructive) {
                    showClearConfirm = true
                } label: {
                    Text("清空书库")
                        .appFont(15, weight: .medium)
                        .foregroundStyle(Color.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(library.books.isEmpty)
            }
        }
    }

    private var sharedContainerAvailable: Bool {
        FileManager.isSharedContainerAvailable
    }

    /// 「分享导入」依赖 App Group，未签名/自签名重签的包拿不到，
    /// 与其让用户在分享面板里撞错误提示，不如在这里说清楚。
    private var storageFooter: String {
        if sharedContainerAvailable {
            return "书籍保存在 App Group 共享容器里，「文件」App → 我的 iPhone → 墨读 可查看；系统分享面板中的「导入到墨读」可用。"
        }
        return "这个安装包没有 App Group 权限（未签名 / 自签名重签常见），分享面板的「导入到墨读」不可用。导入请用书架右上角「+」，或在「文件」App 里长按 EPUB → 共享 → 用其他应用打开 → 墨读。"
    }

    // MARK: - 关于

    private var aboutSection: some View {
        GlassSection(
            "关于",
            footer: "阅读渲染由 Readium 提供，EPUB 元数据解析与封面提取由 EPUBKit 提供；两者均为开源项目。"
        ) {
            GlassRow {
                LabeledContent("版本") {
                    Text(appVersion).foregroundStyle(.secondary)
                }
                .appFont(15)
            }

            GlassRow {
                Link(destination: URL(string: "https://github.com/readium/swift-toolkit")!) {
                    HStack(spacing: 8) {
                        Text("Readium · 阅读渲染")
                            .appFont(15)
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                        Text("3.11").appFont(14).foregroundStyle(.secondary)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
            }

            GlassRow(showsDivider: false) {
                Link(destination: URL(string: "https://github.com/witekbobrowski/EPUBKit")!) {
                    HStack(spacing: 8) {
                        Text("EPUBKit · 导入解析")
                            .appFont(15)
                            .foregroundStyle(.primary)
                        Spacer(minLength: 0)
                        Text("1.x").appFont(14).foregroundStyle(.secondary)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
            }
        }
    }

    private var formattedSize: String {
        let total = library.books.reduce(Int64(0)) { $0 + $1.fileSize }
        return ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(version) (\(build))"
    }
}

/// 设置页里的外观面板（与阅读器内的面板共用同一份绑定）
struct AppearanceSettingsScreen: View {
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        AppearanceSheetContent(appearance: $settings.appearance)
            .navigationTitle("外观与排版")
            .navigationBarTitleDisplayMode(.inline)
    }
}
