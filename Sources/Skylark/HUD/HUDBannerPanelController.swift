import AppKit
import SkylarkCore
import SwiftUI

/// A second borderless, non-activating panel that shows the learned-word
/// banner just below the main HUD pill (`HUDPanelController`).
///
/// Deliberately a *separate* panel rather than growing the pill's own panel:
/// the pill's sizing/positioning code (`HUDMetrics`, `HUDPanelController`) is
/// driven by hardcoded per-state sizes that must stay in lockstep with
/// `HUDView`'s fixed-width layout — the banner's width varies with the
/// learned word(s), which that scheme can't express without either fighting
/// `NSHostingController`'s automatic content-size tracking or hand-rolling
/// text measurement. A dedicated panel, measured and sized here, sidesteps
/// that, keeps the pill's proven sizing untouched, and — because its window
/// frame is always snug to just the banner capsule — there's no dead
/// transparent area for a stray click to land in and get swallowed instead of
/// reaching the app underneath.
@MainActor
final class HUDBannerPanelController {
    /// Gap between the bottom of the pill panel and the top of the banner.
    static let gap: CGFloat = 6

    private let panel: NSPanel
    private let hosting: NSHostingController<LearnedBannerView>
    private let model: HUDModel
    private let pillPanel: HUDPanelController

    init(
        model: HUDModel, pillPanel: HUDPanelController, onUndo: @escaping () -> Void,
        onAccept: @escaping () -> Void, onDecline: @escaping () -> Void,
        onModelOffer: @escaping (ModelOffer, Bool) -> Void
    ) {
        self.model = model
        self.pillPanel = pillPanel

        let view = LearnedBannerView(onUndo: onUndo, onAccept: onAccept, onDecline: onDecline, onModelOffer: onModelOffer)
        hosting = NSHostingController(rootView: view)
        // SwiftUI must never size this window. As the window's own content view
        // it resizes the window during layout, and on a Retina screen a banner
        // with a half-point width never settles: the two recurse until the stack
        // overflows (the 1.5.x launch crash). So it sits inside a plain view and
        // `reposition()` sets the size.
        hosting.sizingOptions = []

        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 10, height: 10),
            styleMask: [.fullSizeContentView, .borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        hosting.view.frame = container.bounds
        hosting.view.autoresizingMask = [.width, .height]
        container.addSubview(hosting.view)
        panel.contentView = container
        panel.level = .statusBar
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.ignoresMouseEvents = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        // Re-anchor whenever the pill panel moves/resizes (screen change,
        // hover expand/collapse) — cheap no-ops while no banner is showing.
        NotificationCenter.default.addObserver(
            self, selector: #selector(reanchor),
            name: NSWindow.didResizeNotification, object: pillPanel.window
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(reanchor),
            name: NSWindow.didMoveNotification, object: pillPanel.window
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(reanchor),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )

        model.onLearnedBannerChange = { [weak self] in self?.refresh() }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func reanchor() {
        guard model.hasBanner else { return }
        reposition()
    }

    private func refresh() {
        hosting.rootView.learnedBanner = model.learnedBanner
        hosting.rootView.modelNotice = model.modelNotice
        guard model.hasBanner else {
            panel.orderOut(nil)
            return
        }
        // A pill that is hidden (HUD style Hidden) may never have been placed
        // on screen, and this banner hangs off its frame.
        if !pillPanel.window.isVisible { pillPanel.reposition() }
        reposition()
        panel.orderFrontRegardless()
    }

    /// Fit the banner, in whole points, and center it under the pill panel's
    /// current frame with a small gap.
    private func reposition() {
        let pillFrame = pillPanel.window.frame
        let fit = hosting.sizeThatFits(in: NSSize(width: 10_000, height: 1_000))
        let size = NSSize(width: fit.width.rounded(.up), height: fit.height.rounded(.up))
        let x = pillFrame.midX - size.width / 2
        let y = pillFrame.minY - Self.gap - size.height
        panel.setFrame(NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height), display: false)
    }
}
