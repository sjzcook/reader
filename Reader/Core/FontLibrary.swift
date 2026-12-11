import Foundation
import Combine
import CoreText

/// 用户导入的字体文件。
///
/// 文件本身存在 `<container>/Library/Fonts/`，元数据存在同目录的 `fonts.json`。
/// `familyName` 给阅读引擎（CSS / Readium）用，`postScriptName` 给 SwiftUI
/// 的 `Font.custom` 用——两者在部分字体上并不相同。
struct ImportedFont: Codable, Identifiable, Hashable {
    let fileName: String
    let displayName: String
    let familyName: String
    let postScriptName: String

    var id: String { fileName }

    var fileURL: URL {
        FileManager.fontsURL.appendingPathComponent(fileName)
    }
}

struct FontImportResult {
    var imported: [ImportedFont] = []
    var skipped: [String] = []
}

/// 自定义字体库：导入、注册、持久化、删除。
@MainActor
final class FontLibrary: ObservableObject {

    @Published private(set) var fonts: [ImportedFont] = []

    private let fileManager = FileManager.default
    private var manifestURL: URL {
        FileManager.fontsURL.appendingPathComponent("fonts.json")
    }

    init() {
        load()
    }

    // MARK: - 查询

    func font(postScriptName: String?) -> ImportedFont? {
        guard let postScriptName else { return nil }
        return fonts.first { $0.postScriptName == postScriptName }
    }

    func font(familyName: String?) -> ImportedFont? {
        guard let familyName else { return nil }
        return fonts.first { $0.familyName == familyName }
    }

    // MARK: - 导入

    func importFonts(from urls: [URL]) -> FontImportResult {
        var result = FontImportResult()

        for url in urls {
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing { url.stopAccessingSecurityScopedResource() }
            }

            let ext = url.pathExtension.lowercased()
            guard ["ttf", "otf", "ttc"].contains(ext) else {
                result.skipped.append(url.lastPathComponent)
                continue
            }

            guard let descriptor = descriptors(at: url).first,
                  let info = fontInfo(from: descriptor, fallbackName: url.deletingPathExtension().lastPathComponent)
            else {
                result.skipped.append(url.lastPathComponent)
                continue
            }

            // 同一个字体族已经导入过就不重复添加，避免选择列表里出现两条一样的字体。
            guard !fonts.contains(where: { $0.familyName == info.familyName })
            else {
                result.skipped.append(url.lastPathComponent)
                continue
            }

            do {
                let destination = uniqueDestination(for: url.lastPathComponent)
                try fileManager.copyItem(at: url, to: destination)
                register(destination)

                let imported = ImportedFont(
                    fileName: destination.lastPathComponent,
                    displayName: info.displayName,
                    familyName: info.familyName,
                    postScriptName: info.postScriptName
                )
                fonts.append(imported)
                result.imported.append(imported)
            } catch {
                DebugLog.error("字体导入失败 \(url.lastPathComponent)：\(error.localizedDescription)")
                result.skipped.append(url.lastPathComponent)
            }
        }

        if !result.imported.isEmpty {
            fonts.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            save()
        }
        return result
    }

    // MARK: - 删除

    func remove(_ font: ImportedFont) {
        let url = font.fileURL
        CTFontManagerUnregisterFontsForURL(url as CFURL, .process, nil)
        try? fileManager.removeItem(at: url)
        fonts.removeAll { $0.fileName == font.fileName }
        save()
    }

    // MARK: - 启动加载

    private func load() {
        _ = FileManager.fontsURL

        if let data = try? Data(contentsOf: manifestURL),
           let decoded = try? JSONDecoder().decode([ImportedFont].self, from: data) {
            fonts = decoded
                .filter { fileManager.fileExists(atPath: $0.fileURL.path) }
                .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
            for font in fonts {
                register(font.fileURL)
            }
            if fonts.count != decoded.count {
                save()
            }
        } else {
            scanExistingFiles()
        }
    }

    /// 没有 manifest 或 manifest 损坏时，从字体目录重新扫描。
    private func scanExistingFiles() {
        let files = (try? fileManager.contentsOfDirectory(
            at: FileManager.fontsURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        var discovered: [ImportedFont] = []
        for url in files {
            let ext = url.pathExtension.lowercased()
            guard ["ttf", "otf", "ttc"].contains(ext) else { continue }
            guard let descriptor = descriptors(at: url).first,
                  let info = fontInfo(from: descriptor, fallbackName: url.deletingPathExtension().lastPathComponent)
            else { continue }
            guard !discovered.contains(where: { $0.familyName == info.familyName }) else { continue }

            register(url)
            discovered.append(ImportedFont(
                fileName: url.lastPathComponent,
                displayName: info.displayName,
                familyName: info.familyName,
                postScriptName: info.postScriptName
            ))
        }

        fonts = discovered.sorted {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
        save()
    }

    // MARK: - 文件与字体描述

    private func uniqueDestination(for fileName: String) -> URL {
        let sanitized = fileName.replacingOccurrences(of: "/", with: "-")
        var candidate = FileManager.fontsURL.appendingPathComponent(sanitized)
        if fileManager.fileExists(atPath: candidate.path) {
            let stem = candidate.deletingPathExtension().lastPathComponent
            let ext = candidate.pathExtension
            candidate = FileManager.fontsURL
                .appendingPathComponent("\(stem)-\(UUID().uuidString.prefix(8)).\(ext)")
        }
        return candidate
    }

    private func descriptors(at url: URL) -> [CTFontDescriptor] {
        guard let array = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor]
        else { return [] }
        return array
    }

    private func fontInfo(from descriptor: CTFontDescriptor, fallbackName: String) -> (displayName: String, familyName: String, postScriptName: String)? {
        let family = CTFontDescriptorCopyAttribute(descriptor, kCTFontFamilyNameAttribute) as? String
        let postScript = CTFontDescriptorCopyAttribute(descriptor, kCTFontNameAttribute) as? String
        let style = CTFontDescriptorCopyAttribute(descriptor, kCTFontStyleNameAttribute) as? String

        let resolvedFamily = family?.nonEmpty ?? postScript?.nonEmpty ?? fallbackName
        let resolvedPostScript = postScript?.nonEmpty ?? resolvedFamily

        var display = resolvedFamily
        if let style = style?.nonEmpty,
           !["regular", "normal", "book"].contains(style.lowercased()) {
            display += " \(style)"
        }

        return (display, resolvedFamily, resolvedPostScript)
    }

    private func register(_ url: URL) {
        var error: Unmanaged<CFError>?
        let registered = CTFontManagerRegisterFontsForURL(url as CFURL, .process, &error)
        if !registered, let error = error?.takeRetainedValue() {
            let code = CFErrorGetCode(error)
            if code != CTFontManagerError.alreadyRegistered.rawValue {
                DebugLog.error("字体注册失败 \(url.lastPathComponent)：\(error)")
            }
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(fonts) else { return }
        try? data.write(to: manifestURL, options: .atomic)
    }
}
