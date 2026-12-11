import SwiftUI

private struct AppFontNameKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// 软件界面字体（PostScript 名）。nil 表示系统字体。
    var appFontName: String? {
        get { self[AppFontNameKey.self] }
        set { self[AppFontNameKey.self] = newValue }
    }
}

private struct AppFontModifier: ViewModifier {
    @Environment(\.appFontName) private var appFontName

    let size: CGFloat
    let weight: Font.Weight

    func body(content: Content) -> some View {
        if let appFontName, !appFontName.isEmpty {
            content.font(.custom(appFontName, size: size).weight(weight))
        } else {
            content.font(.system(size: size, weight: weight))
        }
    }
}

extension View {
    /// 软件界面统一字号入口：设置「全局字体」后会自动切换到该字体，
    /// 未设置时保持原来的系统字体行为。
    func appFont(_ size: CGFloat, weight: Font.Weight = .regular) -> some View {
        modifier(AppFontModifier(size: size, weight: weight))
    }
}
