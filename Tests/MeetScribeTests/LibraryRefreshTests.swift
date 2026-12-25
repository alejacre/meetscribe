import XCTest
@testable import MeetScribe

@MainActor
final class LibraryRefreshTests: XCTestCase {
    func testWatcherReportsExternalChangesInRootAndNewAssetsFolder() async throws {
        let root = try temporaryRoot()
        var changes = 0
        let watcher = LibraryFolderWatcher(debounce: .milliseconds(50)) { changes += 1 }
        defer { watcher.stop() }
        watcher.watch(root: root)

        // `.assets` does not exist yet when watching starts.
        let assets = root.appendingPathComponent(".assets", isDirectory: true)
        try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
        try await wait { changes == 1 }
        let recording = assets.appendingPathComponent("2026-11-25-manual", isDirectory: true)
        try FileManager.default.createDirectory(at: recording, withIntermediateDirectories: true)
        try await wait { changes == 2 }

        // Audio written inside a recording is not a library change.
        try Data("x".utf8).write(to: recording.appendingPathComponent("mic.caf"))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(changes, 2)

        try FileManager.default.removeItem(at: recording)
        try await wait { changes == 3 }

        watcher.stop()
        try Data("x".utf8).write(to: root.appendingPathComponent("note.md"))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(changes, 3)
    }

    func testWatcherPicksUpFolderCreatedAfterStart() async throws {
        let parent = try temporaryRoot()
        let root = parent.appendingPathComponent("nested/Recordings", isDirectory: true)
        var changes = 0
        let watcher = LibraryFolderWatcher(debounce: .milliseconds(50)) { changes += 1 }
        defer { watcher.stop() }
        watcher.watch(root: root)

        // Unrelated changes next to a missing library are not reported.
        try Data("x".utf8).write(to: parent.appendingPathComponent("other.txt"))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(changes, 0)

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await wait { changes == 1 }
        try Data("x".utf8).write(to: root.appendingPathComponent("note.md"))
        try await wait { changes == 2 }

        // Removed and created again, like a drive that is remounted.
        try FileManager.default.removeItem(at: root)
        try await wait { changes == 3 }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try await wait { changes == 4 }
    }

    func testMenuActionFollowsRenamedRecording() throws {
        let root = try temporaryRoot()
        func recording(_ name: String, id: UUID, onDisk: Bool) throws -> RecordingRecord {
            let assets = root.appendingPathComponent(".assets/\(name)", isDirectory: true)
            if onDisk {
                try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
            }
            return RecordingRecord(
                noteURL: root.appendingPathComponent(name + ".md"),
                assetDir: assets,
                modifiedAt: .distantPast,
                manifest: .initial(
                    id: id, startedAt: .distantPast, appName: nil, bundleID: nil, trigger: .manual))
        }
        let id = UUID()
        let old = try recording("2026-12-14-manual", id: id, onDisk: false)
        let renamed = try recording("2026-12-14-pricing", id: id, onDisk: true)
        let deleted = try recording("2026-12-14-gone", id: UUID(), onDisk: false)
        let state = AppState()
        state.recentRecordings = [renamed]

        XCTAssertEqual(state.currentRecording(old), renamed)
        XCTAssertEqual(state.currentRecording(renamed), renamed)
        XCTAssertNil(state.currentRecording(deleted))
    }

    func testListedRecordingDoesNotChangeWhenItsNoteAppears() throws {
        let root = try temporaryRoot()
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".assets/2026-12-14-manual", isDirectory: true),
            withIntermediateDirectories: true)
        let before = try XCTUnwrap(RecordingLibrary.recordings(root: root).first)
        try Data("note".utf8).write(to: before.noteURL)

        XCTAssertFalse(before.hasTranscript)
        let after = try XCTUnwrap(RecordingLibrary.recordings(root: root).first)
        XCTAssertTrue(after.hasTranscript)
        XCTAssertNotEqual(before, after)
    }

    func testMenuSubmenusStayFrozenWhileOpen() {
        let state = AppState()
        let before = record("2026-12-14-manual")
        let after = record("2026-12-14-topic")
        let zoom = DetectedMeeting(bundleID: "us.zoom.xos", appName: "zoom")
        state.recentRecordings = [before]
        state.pendingMeetingPrompts = [zoom]
        XCTAssertEqual(state.menuRecordings, [before])
        XCTAssertEqual(state.menuMeetingPrompts, [zoom])

        state.isMenuOpen = true
        state.recentRecordings = [after]
        state.phase = .recording
        XCTAssertEqual(state.menuRecordings, [before])
        XCTAssertEqual(state.menuMeetingPrompts, [zoom])

        state.isMenuOpen = false
        XCTAssertEqual(state.menuRecordings, [after])
        // A meeting can be recorded next to another one, so its prompt stays.
        XCTAssertEqual(state.menuMeetingPrompts, [zoom])
        state.pendingMeetingPrompts = []
        XCTAssertEqual(state.menuMeetingPrompts, [])
    }

    func testSearchMatchesTheTitleShownInTheList() async throws {
        let root = try temporaryRoot()
        let session = RecordingSession(
            existingNote: root.appendingPathComponent("2026-12-01-ai-release-plan.md"))
        try session.createFolder()
        try Data("body".utf8).write(to: session.noteURL)
        for query in ["AI release plan", "release-plan", "2026-12-01"] {
            let matches = await TranscriptSearch.matchingRecordingIDs(query, root: root)
            XCTAssertEqual(matches.count, 1, query)
        }
        let none = await TranscriptSearch.matchingRecordingIDs("release notes", root: root)
        XCTAssertEqual(none, [])
    }

    func testSelectionFollowsRenamedRecording() async throws {
        let root = try temporaryRoot()
        for name in ["2026-12-01-manual", "2026-12-02-newest"] {
            try RecordingSession(existingNote: root.appendingPathComponent(name + ".md")).createFolder()
        }
        let model = RecordingsViewModel(root: root)
        model.reload(selecting: root.appendingPathComponent("2026-12-01-manual.md"))
        try await wait { !model.isLoading }
        XCTAssertEqual(model.selectedRecording?.basename, "2026-12-01-manual")

        try FileManager.default.moveItem(
            at: root.appendingPathComponent(".assets/2026-12-01-manual"),
            to: root.appendingPathComponent(".assets/2026-12-01-pricing"))
        model.reload()
        try await wait { !model.isLoading }
        XCTAssertEqual(model.selectedRecording?.basename, "2026-12-01-pricing")
    }

    func testRefreshDuringLoadKeepsRequestedSelection() async throws {
        let root = try temporaryRoot()
        for name in ["2026-12-01-first", "2026-12-02-second"] {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(".assets/\(name)", isDirectory: true),
                withIntermediateDirectories: true)
            try Data("note".utf8).write(to: root.appendingPathComponent(name + ".md"))
        }
        let model = RecordingsViewModel(root: root)

        for requested in ["2026-12-01-first", "2026-12-02-second"] {
            model.reload(selecting: root.appendingPathComponent(requested + ".md"))
            model.reload()
            try await wait { !model.isLoading }
            XCTAssertEqual(model.selectedRecording?.basename, requested)
        }

        // A note picked while a refresh loads stays selected.
        let first = try XCTUnwrap(model.recordings.first { $0.basename.hasSuffix("first") })
        model.reload()
        model.selectedID = first.id
        try await wait { !model.isLoading }
        XCTAssertEqual(model.selectedID, first.id)

        // Search results stay visible through a refresh.
        model.query = "second"
        try await wait { !model.isSearching && model.visibleRecordings.count == 1 }
        model.reload()
        XCTAssertEqual(model.visibleRecordings.count, 1)
        try await wait { !model.isLoading }
        XCTAssertFalse(model.isSearching)
        XCTAssertEqual(model.visibleRecordings.count, 1)
    }

    func testSilentCaptureWarnsOnlyWithoutLinkedMeeting() {
        let start = Date(timeIntervalSince1970: 1_000)
        var health = CaptureHealth()
        func problem(_ seconds: TimeInterval, warns: Bool = true) -> RecordingCoordinator.CaptureProblem? {
            RecordingCoordinator.captureProblem(
                health: health,
                recordingStart: start,
                now: start.addingTimeInterval(seconds),
                warnsWhenSilent: warns)
        }
        XCTAssertNil(problem(179))
        XCTAssertEqual(problem(180)?.kind, .silent)
        XCTAssertNil(problem(180, warns: false))

        // A few seconds of sound at the start only postpone the warning.
        health.lastSoundAt = start.addingTimeInterval(8)
        XCTAssertNil(problem(187))
        XCTAssertEqual(problem(188)?.kind, .silent)
    }

    private func record(_ name: String) -> RecordingRecord {
        RecordingRecord(
            noteURL: URL(fileURLWithPath: "/tmp/\(name).md"),
            assetDir: URL(fileURLWithPath: "/tmp/.assets/\(name)"),
            modifiedAt: .distantPast,
            manifest: nil)
    }

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("meetscribe-refresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func wait(
        timeout: TimeInterval = 5,
        until condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }
}
