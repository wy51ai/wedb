import AppKit
import SwiftUI

/// NavigationSplitView exposes no way to style its divider; swapping the class of the hosting
/// NSSplitView skips divider drawing and keeps the detail titlebar background flush with the
/// detail column edge during layout, window resizes, and sidebar dragging.
final class LinelessSplitView: NSSplitView {
    override func drawDivider(in rect: NSRect) {}
    override var dividerColor: NSColor { .clear }

    override func layout() {
        super.layout()
        TitlebarSplitAligner.align(splitView: self)
    }
}

@MainActor
enum TitlebarSplitAligner {
    private static var isAligning = false

    static func align(splitView: NSSplitView) {
        guard !isAligning,
              splitView.isVertical,
              splitView.arrangedSubviews.count >= 2,
              let win = splitView.window,
              let themeFrame = win.contentView?.superview else { return }

        // Only adjust for the primary sidebar/detail split view spanning the full window width.
        let splitRect = splitView.convert(splitView.bounds, to: nil)
        guard abs(splitRect.minX) < 0.5, abs(splitRect.width - themeFrame.bounds.width) < 1 else { return }

        let visibleRects = splitView.arrangedSubviews
            .filter { !$0.isHidden }
            .map { $0.convert($0.bounds, to: nil) }
        guard let detailRect = visibleRects.first(where: { $0.minX > 0 }) else { return }

        isAligning = true
        defer { isAligning = false }
        alignTitlebarBackgrounds(in: themeFrame, targetX: detailRect.minX)
    }

    private static func alignTitlebarBackgrounds(in view: NSView, targetX: CGFloat) {
        if String(describing: type(of: view)) == "NSTitlebarBackgroundView", !view.isHidden, let superview = view.superview {
            let winRect = view.convert(view.bounds, to: nil)
            let delta = targetX - winRect.minX
            if winRect.minX > 0, abs(delta) > 0.25, abs(delta) <= 12 {
                var f = view.frame
                let targetInSuper = superview.convert(NSPoint(x: targetX, y: 0), from: nil).x
                let shift = targetInSuper - f.origin.x
                f.origin.x += shift
                f.size.width -= shift
                view.frame = f
            }
            return
        }
        for sub in view.subviews {
            alignTitlebarBackgrounds(in: sub, targetX: targetX)
        }
    }
}

struct HideSplitDividers: NSViewRepresentable {
    func makeNSView(context: Context) -> ProbeView { ProbeView() }
    func updateNSView(_ nsView: ProbeView, context: Context) {}

    final class ProbeView: NSView {
        private var observers: [NSObjectProtocol] = []

        deinit {
            for token in observers {
                NotificationCenter.default.removeObserver(token)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.apply() }
        }

        private func apply() {
            guard let win = window, let themeFrame = win.contentView?.superview else { return }
            // Remove AppKit's titlebar hairline (which can overhang the sidebar edge by a few points);
            // MainView draws a flush Divider at the top of the detail column instead.
            win.titlebarSeparatorStyle = .none

            var v = superview
            var primarySplit: NSSplitView?
            while let cur = v {
                if type(of: cur) == NSSplitView.self, let split = cur as? NSSplitView {
                    object_setClass(split, LinelessSplitView.self)
                    split.needsDisplay = true
                }
                if let split = cur as? LinelessSplitView {
                    // Divider views are drawn by private classes that ignore drawDivider; alpha 0 keeps them draggable.
                    for d in split.subviews where String(describing: type(of: d)).contains("Divider") { d.alphaValue = 0 }
                    primarySplit = split
                }
                v = cur.superview
            }

            guard let split = primarySplit else { return }
            TitlebarSplitAligner.align(splitView: split)
            installObservers(split: split, themeFrame: themeFrame)
        }

        private func installObservers(split: NSSplitView, themeFrame: NSView) {
            guard observers.isEmpty else { return }
            func watchTitlebar(_ view: NSView) {
                if String(describing: type(of: view)) == "NSTitlebarBackgroundView" {
                    view.postsFrameChangedNotifications = true
                    let token = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) { [weak split] _ in
                        MainActor.assumeIsolated {
                            if let split { TitlebarSplitAligner.align(splitView: split) }
                        }
                    }
                    observers.append(token)
                    return
                }
                for sub in view.subviews { watchTitlebar(sub) }
            }
            watchTitlebar(themeFrame)

            let resizeToken = NotificationCenter.default.addObserver(forName: NSSplitView.didResizeSubviewsNotification, object: split, queue: .main) { [weak split] _ in
                MainActor.assumeIsolated {
                    if let split { TitlebarSplitAligner.align(splitView: split) }
                }
            }
            observers.append(resizeToken)
        }
    }
}
