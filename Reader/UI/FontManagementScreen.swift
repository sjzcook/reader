import SwiftUI
import UniformTypeIdentifiers

/// 字体管理：导入自定义字体，并分别设置「全局字体」与「阅读字体」。
struct FontManagementScreen: View {

    enum Scope: String, CaseIterable, Identifiable {
        case global
        case reading

        var id: String { rawValue }

        var title: String {
            switch self {
            case .global: return "全局字体"
            case .reading: return "阅读字体"
            }
        }
    }

    @EnvironmentObject private var settings: SettingsStore
    @EnvironmentObject private var fontLibrary: FontLibrary

    @State private var scope: Scope = .global
    @State private var showImporter = false
    @State private var importSummary: String?
    @State private var pendingDelete: ImportedFont?

    var body: some View {
        ZStack {
            GlassBackdrop(theme: settings.appearance.theme, animated: false)

            ScrollView {
                VStack(spacing: 22) {
                    scopeSection
                    selectionSection
                    importedSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 36)
            }
            .scrollIndicators(.hidden)
        }
        .navigationTitle("字体管理")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showImporter = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "plus")
                        Text("导入")
                            .appFont(15, weight: .semibold)
                    }
                }
            }
        }
        .sheet(isPresented: $showImporter) {
            DocumentPicker(
                contentTypes: fontContentTypes,
                allowsMultipleSelection: true,
                onPick: { urls in
                    showImporter = false
                    importFonts(urls)
                },
                onCancel: { showImporter = false }
            )
        }
        .alert("字体导入", isPresented: Binding(
            get: { importSummary != nil },
            set: { if !$0 { importSummary = nil } }
        )) {
            Button("好", role: .cancel) { importSummary = nil }
        } message: {
            Text(importSummary ?? "")
        }
        .confirmationDialog(
            "删除字体？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let font = pendingDelete {
                Button("删除 \(font.displayName)", role: .destructive) {
                    delete(font)
                }
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("删除后，如果这个字体正在使用，会自动回到默认字体。")
        }
    }

    private var fontContentTypes: [UTType] {
        var types: [UTType] = [.font]
        for ext in ["ttf", "otf", "ttc"] {
            if let type = UTType(filenameExtension: ext) {
                types.append(type)
            }
        }
        return types
    }

    // MARK: - 分类

    private var scopeSection: some View {
        GlassSection("字体用途", footer: footer) {
            GlassRow(showsDivider: false) {
                Picker("字体用途", selection: $scope) {
                    ForEach(Scope.allCases) { scope in
                        Text(scope.title).tag(scope)
                    }
                }
                .pickerStyle(.segmented)
            }
        }
    }

    private var footer: String {
        switch scope {
        case .global:
            return "全局字体用于书架、设置、工具栏等软件界面，不会改变书里的正文。"
        case .reading:
            return "阅读字体用于书里的正文，Readium 与 Foliate 两套引擎共用。打开「使用书籍自带排版」时不生效。"
        }
    }

    // MARK: - 选择

    private var selectionSection: some View {
        GlassSection(scope.title) {
            if scope == .global {
                globalFontRows
            } else {
                readingFontRows
            }
        }
    }

    @ViewBuilder
    private var globalFontRows: some View {
        fontRow(
            name: "系统默认",
            previewName: nil,
            selected: settings.globalFontName == nil
        ) {
            settings.globalFontName = nil
        }

        ForEach(fontLibrary.fonts) { font in
            fontRow(
                name: font.displayName,
                previewName: font.postScriptName,
                selected: settings.globalFontName == font.postScriptName
            ) {
                settings.globalFontName = font.postScriptName
            }
        }
    }

    @ViewBuilder
    private var readingFontRows: some View {
        fontRow(
            name: "原书字体",
            previewName: nil,
            selected: settings.appearance.fontFamily == nil
        ) {
            settings.appearance.fontFamily = nil
        }

        ForEach(readingFontOptions.indices, id: \.self) { index in
            let option = readingFontOptions[index]
            fontRow(
                name: option.name,
                previewName: option.id,
                selected: settings.appearance.fontFamily == option.id
            ) {
                settings.appearance.fontFamily = option.id
            }
        }
    }

    private var readingFontOptions: [(id: String, name: String)] {
        var options = AppearanceSettings.fontChoices.compactMap { choice -> (id: String, name: String)? in
            guard let id = choice.id else { return nil }
            return (id, choice.name)
        }

        let existing = Set(options.map { $0.id })
        for font in fontLibrary.fonts where !existing.contains(font.familyName) {
            options.append((font.familyName, font.displayName))
        }
        return options
    }

    private func fontRow(
        name: String,
        previewName: String?,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        GlassRow {
            Button(action: action) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name)
                            .appFont(15, weight: .medium)
                            .foregroundStyle(.primary)
                        Text("字体预览 Aa 123")
                            .font(previewFont(previewName))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if selected {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.tint)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func previewFont(_ name: String?) -> Font {
        guard let name, !name.isEmpty else {
            return .system(size: 14)
        }
        return .custom(name, size: 14)
    }

    // MARK: - 已导入字体

    private var importedSection: some View {
        GlassSection(
            "已导入字体",
            footer: fontLibrary.fonts.isEmpty
                ? "还没有导入字体。点右上角「导入」添加 .ttf / .otf / .ttc 文件。"
                : "字体文件保存在 App 的字体目录里，删除后对应的字体文件也会一并移除。"
        ) {
            if fontLibrary.fonts.isEmpty {
                GlassRow(showsDivider: false) {
                    Text("暂无自定义字体")
                        .appFont(14)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(fontLibrary.fonts) { font in
                    GlassRow(showsDivider: font.id != fontLibrary.fonts.last?.id) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(font.displayName)
                                    .appFont(15, weight: .medium)
                                Text(font.postScriptName)
                                    .appFont(11)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                            Button(role: .destructive) {
                                pendingDelete = font
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(.red)
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("删除 \(font.displayName)")
                        }
                    }
                }
            }
        }
    }

    // MARK: - 动作

    private func importFonts(_ urls: [URL]) {
        let result = fontLibrary.importFonts(from: urls)
        if result.skipped.isEmpty {
            importSummary = result.imported.isEmpty
                ? "没有导入新的字体。"
                : "已导入 \(result.imported.count) 个字体。"
        } else if result.imported.isEmpty {
            importSummary = "没有导入新的字体，可能已经存在或文件格式不受支持。"
        } else {
            importSummary = "已导入 \(result.imported.count) 个字体，跳过 \(result.skipped.count) 个。"
        }
    }

    private func delete(_ font: ImportedFont) {
        if settings.globalFontName == font.postScriptName {
            settings.globalFontName = nil
        }
        if settings.appearance.fontFamily == font.familyName {
            settings.appearance.fontFamily = nil
        }
        fontLibrary.remove(font)
        pendingDelete = nil
    }
}
