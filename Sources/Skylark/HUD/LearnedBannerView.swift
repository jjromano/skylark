import SkylarkCore
import SwiftUI

/// The compact capsule that asks "Add "word" to your dictionary?" after a
/// correction, then confirms with an Undo. Also offers new models. Shown just
/// below the HUD pill. Hosted in its own `HUDBannerPanelController` panel (not merged into the pill's own
/// panel) so its window frame always stays snug to just this capsule — no
/// dead transparent area around it for a stray click to land in and get
/// swallowed instead of reaching the app underneath.
struct LearnedBannerView: View {
    @Bindable var model: HUDModel
    var onUndo: () -> Void
    var onAccept: () -> Void
    var onDecline: () -> Void
    var onModelOffer: (ModelOffer, _ accepted: Bool) -> Void

    var body: some View {
        if let banner = model.learnedBanner {
            capsule(for: banner)
                .transition(.move(edge: .top).combined(with: .opacity))
                .animation(.easeInOut(duration: 0.18), value: model.learnedBanner)
        } else if let notice = model.modelNotice {
            capsule(for: notice)
        } else {
            // Never empty: when the last banner closes, AppKit resizes this
            // panel to its content, and empty content overflows the stack in
            // layout and kills the app (the 1.5.0 launch crash).
            Color.clear.frame(width: 10, height: 10)
        }
    }

    @ViewBuilder
    private func capsule(for notice: HUDModel.ModelNotice) -> some View {
        styled {
            switch notice {
            case let .message(text):
                label(text)
            case let .offer(offer):
                label(offer.prompt)
                Button("Download") { onModelOffer(offer, true) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                Button("Not now") { onModelOffer(offer, false) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
            }
        }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white.opacity(0.9))
            .lineLimit(1)
            .fixedSize()
    }

    @ViewBuilder
    private func capsule(for banner: LearnedBanner) -> some View {
        styled {
            label(banner.phase == .learned ? "✨ \(banner.text)" : banner.text)

            if banner.phase == .suggested {
                Button("Add", action: onAccept)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                Button("No", action: onDecline)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
            }

            if banner.phase == .learned {
                Button("Undo", action: onUndo)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
    }

    private func styled(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 8, content: content)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            ZStack {
                Capsule(style: .continuous).fill(.ultraThinMaterial)
                Capsule(style: .continuous).fill(.black.opacity(0.30))
            }
            .overlay(Capsule(style: .continuous).strokeBorder(.white.opacity(0.10)))
        )
        .fixedSize()
        .padding(2)
    }
}
