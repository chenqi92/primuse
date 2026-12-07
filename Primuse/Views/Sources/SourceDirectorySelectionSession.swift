import Foundation

/// Snapshot of the scan scope when a directory picker is opened. Both source
/// screens use it to trigger one scan after the picker closes instead of
/// starting a scan for every checkbox tap.
struct SourceDirectorySelectionSession {
    let sourceID: String
    let previousDirectories: [String]
}
