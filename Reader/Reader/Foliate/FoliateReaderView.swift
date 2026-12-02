import SwiftUI
import WebKit

/// foliate-js 的 WKWebView 宿主。
///
/// 翻页/点击手势由 `shell.js` 在书页 iframe 里处理（按视口坐标换算，
/// 分页模式下 iframe 会被拉宽到整节所有页，不能用 iframe 自身宽度当分母），
/// 原生侧只负责把 WebView 放进 SwiftUI 层级。
struct FoliateReaderView: UIViewRepresentable {
    let session: FoliateSession

    func makeUIView(context: Context) -> WKWebView {
        session.webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // 外观变化由 FoliateReadingContainer 调 session.scheduleAppearance 处理。
    }
}
