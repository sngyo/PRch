import Foundation

/// A preferences domain for one test: a plist in its own temporary directory. A named domain
/// would live in ~/Library/Preferences, where removing it leaves an empty plist behind; the
/// preferences daemon writes that file back even after it is deleted.
func testPreferencesSuite() throws -> String {
    let directory = URL.temporaryDirectory.appending(path: "dev.prch.tests.\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appending(path: "preferences").path
}

extension UserDefaults {
    /// Removes a domain made by `testPreferencesSuite()` with its directory. The daemon does
    /// not recreate a deleted directory, so the test leaves nothing behind.
    func removeTestDomain(_ suite: String) {
        let directory = URL(filePath: suite).deletingLastPathComponent()
        precondition(directory.lastPathComponent.hasPrefix("dev.prch.tests."), "Not a test domain: \(suite)")
        removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }
}
