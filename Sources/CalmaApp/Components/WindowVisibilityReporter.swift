import AppKit
import SwiftUI

/// Reports whether the window hosting a view is really on screen.
///
/// `onAppear`/`onDisappear` aren't reliable for this: SwiftUI doesn't always call `onDisappear` when a
/// window closes, which left Calma polling as if a window were still open. This watches the window itself,
/// and also reports `false` while the window is completely covered by other windows.
struct WindowVisibilityReporter: NSViewRepresentable {
    let onChange: (Bool) -> Void

    func makeNSView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: TrackingView, context: Context) {
        nsView.onChange = onChange
    }

    final class TrackingView: NSView {
        var onChange: ((Bool) -> Void)?
        private var lastReported: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                center.addObserver(self, selector: #selector(windowChanged),
                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
                center.addObserver(self, selector: #selector(windowWillClose),
                                   name: NSWindow.willCloseNotification, object: window)
            }
            windowChanged()
        }

        @objc private func windowChanged() {
            report(window.map { $0.isVisible && $0.occlusionState.contains(.visible) } ?? false)
        }

        /// The window still counts as visible while it's closing, so don't ask it.
        @objc private func windowWillClose() {
            report(false)
        }

        private func report(_ visible: Bool) {
            guard visible != lastReported else { return }
            lastReported = visible
            // Deferred: this can run while SwiftUI is updating views, when changing state isn't allowed.
            DispatchQueue.main.async { [weak self] in self?.onChange?(visible) }
        }
    }
}

extension View {
    /// Calls `onChange` when the window showing this view comes on screen or leaves it.
    func onWindowVisibilityChange(_ onChange: @escaping (Bool) -> Void) -> some View {
        background(WindowVisibilityReporter(onChange: onChange))
    }
}
