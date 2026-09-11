import Foundation
import XCTest

/// Isolated `UserDefaults` suites for tests.
///
/// `UserDefaults(suiteName:)` normally persists through cfprefsd into
/// `~/Library/Preferences/<suite>.plist`, and `removePersistentDomain(forName:)`
/// only clears the keys: cfprefsd asynchronously rewrites an empty plist instead
/// of deleting it, so every test run leaked hundreds of empty files. Using an
/// absolute file path as the suite name makes cfprefsd back the domain with that
/// file instead, keeping everything under the temporary directory where `purge`
/// can remove it wholesale.
enum TestDefaults {
    static let prefix = "test.meetscribe"

    /// Returns a fresh, empty suite backed by a file in the temporary directory.
    /// Callers must `purge` it when done.
    static func make(_ label: String) throws -> (defaults: UserDefaults, suite: String) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "\(prefix).\(label).\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true)
        let suite = directory.appendingPathComponent("defaults.plist").path
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    /// Clears the domain and removes its backing directory.
    static func purge(_ suite: String) {
        if let defaults = UserDefaults(suiteName: suite) {
            defaults.removePersistentDomain(forName: suite)
            defaults.synchronize()
        }
        let directory = URL(fileURLWithPath: suite).deletingLastPathComponent()
        try? FileManager.default.removeItem(at: directory)
    }
}
