import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os

/// AX implementation of `CorrectionFieldReading`: builds a `CorrectionWatch` for
/// a just-settled insertion and re-reads that region on demand. Text written
/// through AX is found by offset; pasted text (browsers, Slack and other
/// Electron apps) is found by its words, see `PastedRegion`. All AX work
/// runs on the main actor. Never logs field text (privacy rule) — only the
/// pass/fail of the read.
public final class AXCorrectionFieldReader: CorrectionFieldReading, @unchecked Sendable {
    /// Extra UTF-16 units read past `finalText`, so a correction that *lengthens*
    /// the text is still captured. Trailing field text pulled in by the slack
    /// diffs out as harmless inserts (never a single-token substitution).
    private static let slack = 40
    /// Fields longer than this aren't watched after a paste: each poll reads the
    /// whole value.
    private static let maxPastedFieldLength = 20_000
    /// Waits before each attempt to find pasted text, covering both a browser
    /// building its Accessibility tree and the page rendering the paste.
    private static let pasteLookupDelays: [Duration] = [
        .milliseconds(50), .milliseconds(150), .milliseconds(250), .milliseconds(400), .milliseconds(600),
    ]

    public init() {}

    // MARK: - Watch construction (settle time)

    /// Build a watch for a settled AX insertion, or nil when it must not be
    /// watched: non-AX token, focus already moved, secure field, excluded app,
    /// or an unreadable caret. Runs at settle time, milliseconds after the
    /// insert/replace, so the caret still sits at the end of `finalText`.
    @MainActor
    public func makeWatch(token: InsertionToken, finalText: String, bundleID: String?) -> CorrectionWatch? {
        guard case let .ax(element) = token.method else { return nil }
        guard !finalText.isEmpty else { return nil }
        guard !CorrectionTarget.isExcludedApp(bundleID) else { return nil }
        // Focus must still be the token's element.
        guard let focused = AXTextReader.focusedElement(), CFEqual(focused, element) else { return nil }
        guard !AXTextReader.isSecure(element) else { return nil }
        guard let caret = AXTextReader.selectedRange(element) else { return nil }
        let anchor = caret.location - AXTextReader.utf16Count(finalText)
        guard anchor >= 0 else { return nil }
        return CorrectionWatch(token: token, finalText: finalText, anchorLocation: anchor)
    }

    /// Build a watch for pasted text, or nil when the paste didn't land, the
    /// field is secure or excluded, or its text can't be read back (Google Docs
    /// draws its own text, for example). `app` is the app that was frontmost when
    /// the insertion settled. Suspends for up to ~2 s; never on the paste path.
    public func makePastedWatch(token: InsertionToken, finalText: String, app: NSRunningApplication) async -> CorrectionWatch? {
        guard case .paste = token.method, let bundleID = app.bundleIdentifier,
              !CorrectionTarget.isExcludedApp(bundleID)
        else { return nil }
        let pid = app.processIdentifier
        guard await token.confirmedLanding() == .readConfirmed else { return nil }
        for delay in Self.pasteLookupDelays {
            try? await Task.sleep(for: delay)
            if let region = await Self.locate(finalText, pid: pid) {
                return CorrectionWatch(token: token, finalText: finalText, anchorLocation: 0, pasted: region)
            }
        }
        return nil
    }

    @MainActor
    private static func locate(_ text: String, pid: pid_t) -> PastedRegion? {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let element = AXTextReader.focusedElement(pid: pid),
              !AXTextReader.isSecure(element),
              let value = AXTextReader.value(of: element, limit: maxPastedFieldLength),
              let surroundings = PastedRegion.Surroundings(
                  of: text, in: value, caret: AXTextReader.selectedRange(element)?.location)
        else { return nil }
        return PastedRegion(element: element, pid: pid, surroundings: surroundings)
    }

    @MainActor
    private static func read(_ region: PastedRegion) -> CorrectionReadback {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == region.pid,
              let focused = AXTextReader.focusedElement(pid: region.pid), CFEqual(focused, region.element),
              !AXTextReader.isSecure(focused),
              let value = AXTextReader.value(of: focused, limit: maxPastedFieldLength),
              let text = region.surroundings.region(in: value)
        else { return .invalid }
        return .text(text)
    }

    // MARK: - Readback (poll time)

    public func readback(_ watch: CorrectionWatch) async -> CorrectionReadback {
        await MainActor.run { Self.read(watch) }
    }

    @MainActor
    private static func read(_ watch: CorrectionWatch) -> CorrectionReadback {
        if let region = watch.pasted { return read(region) }
        guard case let .ax(element) = watch.token.method else { return .invalid }
        // Focus must still be the same element, and it must not have become secure.
        guard let focused = AXTextReader.focusedElement(), CFEqual(focused, element) else { return .invalid }
        guard !AXTextReader.isSecure(element) else { return .invalid }
        guard let valueLength = AXTextReader.numberOfCharacters(element) else { return .invalid }

        let start = watch.anchorLocation
        guard start >= 0, start <= valueLength else { return .invalid }
        let want = AXTextReader.utf16Count(watch.finalText) + slack
        let length = min(want, valueLength - start)
        guard length >= 0 else { return .invalid }
        guard let text = AXTextReader.string(in: element, range: CFRange(location: start, length: length)) else {
            return .invalid
        }
        return .text(text)
    }
}
