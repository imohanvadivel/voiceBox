import AppKit
import SwiftUI

/// Size of the title-bar row `RootView` draws under the (transparent) window title bar.
struct TitleBarMetrics: Equatable {
    /// Row height: the window's own title-bar height, so the traffic lights sit centered in it
    /// (38pt on macOS 14–15 with the compact toolbar, 40pt on macOS 26).
    var height: CGFloat = Theme.Dense.titleBarHeight
    /// Room for the close / minimize / zoom buttons; small in full screen, where they're hidden.
    var leadingInset: CGFloat = 78
}

/// Configures the hosting window once: hidden, transparent title with full-size content, and an
/// empty compact toolbar so the title bar is tall enough for the dense title-bar row (title, task
/// tabs, Downloads button) that `RootView` draws itself. Reports the resulting metrics.
///
/// The window has a fixed size (`.windowResizability(.contentSize)` with RootView's fixed frame).
struct WindowChromeConfigurator: NSViewRepresentable {
    @Binding var metrics: TitleBarMetrics

    func makeNSView(context: Context) -> NSView {
        let view = ConfiguratorView()
        view.onMetrics = { metrics in
            if self.metrics != metrics { self.metrics = metrics }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class ConfiguratorView: NSView {
        var onMetrics: ((TitleBarMetrics) -> Void)?
        private var observers: [NSObjectProtocol] = []

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarSeparatorStyle = .none
            if window.toolbar == nil {
                let toolbar = NSToolbar(identifier: "VoiceBox.titlebar")
                toolbar.allowsUserCustomization = false
                toolbar.displayMode = .iconOnly
                window.toolbar = toolbar
            }
            window.toolbarStyle = .unifiedCompact
            window.backgroundColor = NSColor(Theme.Surface.chrome)
            window.collectionBehavior.insert(.fullScreenNone)
            for name in [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                })
            }
            // Layout settles after this call; measure on the next turn.
            DispatchQueue.main.async { [weak self] in self?.report() }
        }

        /// With a fixed content size, SwiftUI orders its hosting view above the title-bar container,
        /// which hides the traffic lights and takes their clicks. Keep the container on top, as
        /// AppKit does (its empty areas pass clicks through to the title-bar row below).
        private func raiseTitlebar(in window: NSWindow) {
            guard let container = window.standardWindowButton(.closeButton)?.superview?.superview,
                  let themeFrame = container.superview, themeFrame.subviews.last !== container else { return }
            themeFrame.addSubview(container, positioned: .above, relativeTo: nil)
        }

        private func report() {
            guard let window else { return }
            raiseTitlebar(in: window)
            let fullScreen = window.styleMask.contains(.fullScreen)
            let titleBar = window.frame.height - window.contentLayoutRect.height
            var metrics = TitleBarMetrics()
            if !fullScreen, titleBar > 0 {
                metrics.height = max(Theme.Dense.titleBarHeight - 2, min(titleBar, 52))
            }
            if fullScreen {
                metrics.leadingInset = Theme.Spacing.md
            } else if let zoom = window.standardWindowButton(.zoomButton), zoom.superview != nil {
                metrics.leadingInset = zoom.convert(zoom.bounds, to: nil).maxX + Theme.Spacing.md + 2
            }
            onMetrics?(metrics)
        }
    }
}

/// Transparent area that moves the window when dragged and zooms (or minimizes, per the user's
/// Dock setting) on double-click, like a native title bar. Placed behind the title-bar row.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            if event.clickCount == 2 {
                let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
                switch action {
                case "Minimize": window.performMiniaturize(nil)
                case "None": break
                default: window.performZoom(nil)
                }
            } else {
                window.performDrag(with: event)
            }
        }
    }
}
