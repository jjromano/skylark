import ApplicationServices
import Foundation

/// Shared, main-actor Accessibility primitives for reading a focused text
/// element — the focused element, its secure/subrole status, caret/selection
/// range, character count, and a bounded substring. Both `AXCorrectionFieldReader`
/// (auto-learn re-reads) and `AXFieldContextReader` (context-aware cleanup) build
/// on these, so the raw AX plumbing lives in exactly one place. Never logs field
/// text (privacy rule) — callers get only the values, never a log line.
enum AXTextReader {
    @MainActor
    static func focusedElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef
        else {
            return nil
        }
        return (focusedRef as! AXUIElement)
    }

    /// The focused element of one app. Browsers and Electron apps build no
    /// Accessibility tree until a client reads the application's role, and then
    /// need about 100 ms, so the first call on such an app returns nil: retry.
    /// The timeout bounds how long a hung app can hold the main actor.
    @MainActor
    static func focusedElement(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        wakeTree(of: app)
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref
        else { return nil }
        let element = ref as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.25)
        return element
    }

    /// See `focusedElement(pid:)`. Harmless in apps whose tree is always built.
    @MainActor
    static func wakeTree(of app: AXUIElement) {
        var role: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(app, kAXRoleAttribute as CFString, &role)
    }

    /// The element's whole text, or nil when unreadable or longer than `limit`
    /// UTF-16 units (a terminal's scrollback, a long document).
    @MainActor
    static func value(of element: AXUIElement, limit: Int) -> String? {
        if let count = numberOfCharacters(element), count > limit { return nil }
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &ref) == .success,
              let text = ref as? String, utf16Count(text) <= limit
        else { return nil }
        return text
    }

    /// The application that owns keyboard focus (the frontmost app).
    @MainActor
    static func focusedApplication() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var appRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &appRef) == .success,
              let appRef
        else {
            return nil
        }
        return (appRef as! AXUIElement)
    }

    @MainActor
    static func isSecure(_ element: AXUIElement) -> Bool {
        var subroleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success else {
            return false
        }
        return CorrectionTarget.isSecureSubrole(subroleRef as? String)
    }

    @MainActor
    static func selectedRange(_ element: AXUIElement) -> CFRange? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &ref) == .success,
              let ref else { return nil }
        var range = CFRange()
        guard AXValueGetValue(ref as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    @MainActor
    static func numberOfCharacters(_ element: AXUIElement) -> Int? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &ref) == .success,
              let count = ref as? Int
        else {
            return nil
        }
        return count
    }

    @MainActor
    static func string(in element: AXUIElement, range: CFRange) -> String? {
        var mutableRange = range
        guard let rangeValue = AXValueCreate(.cfRange, &mutableRange) else { return nil }
        var ref: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            rangeValue,
            &ref
        ) == .success else { return nil }
        return ref as? String
    }

    static func utf16Count(_ text: String) -> Int { text.utf16.count }
}
