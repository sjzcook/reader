import Foundation
import CoreGraphics

extension AppearanceSettings {

    /// 下发给 foliate 的 CSS。
    ///
    /// `publisherStyles` 打开时返回空串——这才是「原书版式」：foliate 只在
    /// `setStyles` 收到内容时才往书里插 `<style>`，空串意味着一个字节都不注入。
    var foliateStylesheet: String {
        guard !publisherStyles else { return "" }

        let size = String(format: "%.1f", fontSize)
        let lineHeightValue = String(format: "%.2f", lineHeight)
        let spacing = String(format: "%.2f", paragraphSpacing)

        var rules: [String] = [
            "html { font-size: \(size)px !important; }",
            "body { font-size: \(size)px !important; color: \(theme.textColorHex) !important; background-color: \(theme.backgroundColorHex) !important; }",
            "p, li, blockquote, dd { line-height: \(lineHeightValue) !important; margin: 0 0 \(spacing)em 0 !important; \(justify ? "text-align: justify !important;" : "") }",
        ]

        if let fontFamily, !fontFamily.isEmpty {
            let escaped = fontFamily.replacingOccurrences(of: "\"", with: "\\\"")
            rules.append("body, p, div, span, li, blockquote { font-family: \"\(escaped)\" !important; }")
        }

        if theme == .dark {
            rules.append("a:link, a:visited { color: #7FB0FF !important; }")
        }

        return rules.joined(separator: "\n")
    }

    /// 递给 `renderer.setAttribute` 的布局参数（见 foliate-js 的 paginator 属性）。
    func foliateLayout(viewport: CGSize) -> [String: Any] {
        let width = max(240, viewport.width)
        // 双栏只在「分页 + 横屏」时有意义；滚动模式下强制单栏，否则正文会只剩半屏宽。
        let columns = (!isScrolling && twoColumns && viewport.width > viewport.height) ? 2 : 1
        return [
            "flow": isScrolling ? "scrolled" : "paginated",
            "columns": columns,
            "maxInlineSize": Double(width / CGFloat(columns)),
            "gap": 7.0,
            "verticalMargin": 0.0,
            // shell.js 在 curl 模式下不再自己翻页，而是把方向回传给原生，
            // 由原生截屏并播放仿真翻页动画。
            "pageTurn": usesPageCurl ? "curl" : "slide",
        ]
    }
}
