import Foundation

/// A recommended on-device model Skylark offers to download when it's missing.
/// Add a case when a new recommended model ships; its raw value is persisted
/// when the user says no, so never reuse one.
public enum ModelOffer: String, CaseIterable, Sendable {
    case parakeetUltra = "parakeet-ultra"
    case s1Mini = "s1-mini"

    public var prompt: String {
        switch self {
        case .parakeetUltra: return "New speech model: Parakeet Ultra (610 MB). Fewer errors, works offline."
        case .s1Mini: return "New cleanup model: S1-mini by Superwhisper (484 MB). Fast, works offline."
        }
    }

    public var successNote: String {
        switch self {
        case .parakeetUltra: return "Parakeet Ultra is ready"
        case .s1Mini: return "S1-mini is ready. Choose it in Settings, General, Cleanup."
        }
    }

    public var failureNote: String {
        switch self {
        case .parakeetUltra: return "Couldn\u{2019}t download Parakeet Ultra. Try again in Settings, Models."
        case .s1Mini: return "Couldn\u{2019}t download S1-mini. Try again in Settings, Models."
        }
    }

    /// What to offer, in order: missing, and not already turned down.
    public static func pending(missing: Set<ModelOffer>, declined: [String]) -> [ModelOffer] {
        allCases.filter { missing.contains($0) && !declined.contains($0.rawValue) }
    }
}
