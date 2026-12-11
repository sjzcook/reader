import UIKit
import QuartzCore

/// 仿真翻页动画。
///
/// 两套渲染引擎（Readium 的原生导航器、Foliate 的 WKWebView）都无法直接
/// 在内部播放「纸张卷起」效果，所以这里统一用同一套办法：
///
/// 1. 翻页前把当前可见页面截成一张快照，盖在阅读区域上面；
/// 2. 让引擎立刻（无动画）切到新页；
/// 3. 在快照的容器层上跑 Core Animation 的 `pageCurl` 转场，把快照卷走，
///    露出下面的新页面。
///
/// 这样做的好处是引擎侧只需要「翻页」这一个动作，不需要改动排版；
/// 代价是动画期间旧页是静态图片，但翻页过程本身只有 0.55 秒。
@MainActor
enum PageCurlAnimator {

    static let duration: TimeInterval = 0.55

    /// 给 `view` 盖一层当前内容的快照，返回这层快照容器。
    ///
    /// 调用方应在真正翻页之前调用，翻页成功后再调用 `animate(overlay:forward:)`，
    /// 翻页失败（已经在书首/书尾）时调用 `cancel(_:)`。
    static func overlay(of view: UIView, background: UIColor = .clear) -> UIView? {
        guard view.window != nil, view.bounds.width > 0, view.bounds.height > 0 else {
            return nil
        }

        let container = UIView(frame: view.frame)
        container.autoresizingMask = view.autoresizingMask
        // 书页背景可能是透明的（尤其「原书版式」），垫一层当前主题色，
        // 避免快照下面的新页面透出来，翻页动画看起来像重影。
        container.backgroundColor = background
        container.isUserInteractionEnabled = false

        let snapshot: UIView
        if let viewSnapshot = view.snapshotView(afterScreenUpdates: false) {
            snapshot = viewSnapshot
        } else {
            // WKWebView 偶尔拿不到 `snapshotView`，退化为一次屏幕绘制。
            let renderer = UIGraphicsImageRenderer(bounds: view.bounds)
            let image = renderer.image { _ in
                view.drawHierarchy(in: view.bounds, afterScreenUpdates: false)
            }
            snapshot = UIImageView(image: image)
        }

        snapshot.frame = container.bounds
        snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(snapshot)

        if let superview = view.superview {
            superview.insertSubview(container, aboveSubview: view)
        } else {
            view.addSubview(container)
        }
        return container
    }

    /// 播放翻页动画并移除快照。`forward` 为 true 时页面从右向左卷走，
    /// 否则从左向右卷走。
    static func animate(overlay: UIView, forward: Bool) async {
        if UIAccessibility.isReduceMotionEnabled {
            overlay.removeFromSuperview()
            return
        }

        let transition = CATransition()
        transition.type = CATransitionType(rawValue: "pageCurl")
        transition.subtype = forward ? .fromRight : .fromLeft
        transition.duration = duration
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        transition.fillMode = .forwards

        overlay.layer.add(transition, forKey: "pageCurl")
        // 移除快照就是这次转场的「结束状态」：空容器。动画结束后再把容器本身撤掉。
        overlay.subviews.forEach { $0.removeFromSuperview() }

        try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
        overlay.removeFromSuperview()
    }

    /// 翻页没有发生（书首/书尾）时直接撤掉快照。
    static func cancel(_ overlay: UIView?) {
        overlay?.removeFromSuperview()
    }
}
