import Foundation

/// Swift Student Challenge 2027 competition build switch.
///
/// When `isEnabled` is true the app is configured for offline judging:
/// - iCloud sync and subscription (Markable Plus) entry points are hidden
///   in Settings (the feature code itself is kept, only the UI entry
///   points and background sync are gated off).
/// - The interface defaults to English.
/// - A demo notebook is seeded on first launch so judges can see the
///   highlights within three minutes.
/// - No sign-in is required and no network connection is needed.
///
/// Set `isEnabled` to false to restore the regular build behaviour.
enum CompetitionBuild {
    static let isEnabled = true
}
