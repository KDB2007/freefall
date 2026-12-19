import Carbon.HIToolbox
import Foundation

/// Reads system-wide keyboard state helpers that have no AppKit equivalent.
enum SecureInput {
    /// Whether any app has secure keyboard entry on (password fields, login windows). While it
    /// is on the system hides keystrokes from event taps, and Freefall should not observe the
    /// screen speculatively: the user may be typing a secret.
    static var isEnabled: Bool { IsSecureEventInputEnabled() }
}
