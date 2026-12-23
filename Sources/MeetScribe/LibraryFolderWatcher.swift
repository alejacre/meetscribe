import Foundation

/// Reports when notes or recordings are added, renamed, or removed outside the
/// app (Finder, a sync job, a script), so the menu and the recordings browser
/// never list files that no longer exist.
///
/// Watches the output folder and its `.assets` directory. Only directory
/// entries are observed: audio written inside a recording's own folder does not
/// trigger it. Bursts are coalesced into one callback.
@MainActor
final class LibraryFolderWatcher {
    private let debounce: Duration
    private let onChange: @MainActor () -> Void
    private var root: URL?
    private var sources: [any DispatchSourceFileSystemObject] = []
    private var watchesRoot = false
    private var pendingChange: Task<Void, Never>?

    init(
        debounce: Duration = .seconds(1),
        onChange: @escaping @MainActor () -> Void
    ) {
        self.debounce = debounce
        self.onChange = onChange
    }

    func watch(root: URL) {
        self.root = root
        pendingChange?.cancel()
        pendingChange = nil
        openSources()
    }

    func stop() {
        root = nil
        pendingChange?.cancel()
        pendingChange = nil
        closeSources()
    }

    /// Starts watching the output folder itself once it exists.
    func rearmIfNeeded() {
        guard let root, !watchesRoot, Self.isDirectory(root) else { return }
        openSources()
    }

    private func openSources() {
        closeSources()
        guard let root else { return }
        if observe(root) {
            watchesRoot = true
            observe(root.appendingPathComponent(".assets", isDirectory: true))
            return
        }
        let isMissing = errno == ENOENT
        // Not created yet, or on a drive that is not mounted: wait for it from
        // the nearest folder that exists.
        var ancestor = root.standardizedFileURL
        while ancestor.path != "/" {
            ancestor.deleteLastPathComponent()
            if observe(ancestor) { break }
        }
        // Created between the two attempts. A folder without permission would
        // retry forever.
        if isMissing, Self.isDirectory(root) { scheduleChange() }
    }

    @discardableResult
    private func observe(_ directory: URL) -> Bool {
        let descriptor = open(directory.path, O_EVTONLY)
        guard descriptor >= 0 else { return false }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor,
            eventMask: [.write, .rename, .delete, .revoke],
            queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.scheduleChange() }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        sources.append(source)
        return true
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    private func closeSources() {
        sources.forEach { $0.cancel() }
        sources = []
        watchesRoot = false
    }

    private func scheduleChange() {
        guard pendingChange == nil else { return }
        let debounce = debounce
        pendingChange = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self else { return }
            pendingChange = nil
            // `.assets` may have just been created, and a replaced directory
            // leaves its descriptor pointing at the old one.
            let watchedRoot = watchesRoot
            openSources()
            // Changes in a parent folder matter only when the library appears.
            if watchedRoot || watchesRoot { onChange() }
        }
    }
}
