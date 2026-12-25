import Foundation

/// Owns the task list, persists it as JSON in Documents, and routes
/// start/pause/remove to the right engine. Engine failures (including
/// "engine not linked") are stored on the task and shown in the UI.
@MainActor
final class TaskStore: ObservableObject {
    @Published private(set) var tasks: [DownloadTask] = []
    /// Latest live engine stats (rate/peers/seeds) per task, not persisted.
    @Published private(set) var liveStats: [UUID: EngineProgress] = [:]
    /// Link handed over from another app / the home tab, consumed by ParseView.
    @Published var pendingParseText: String?
    /// .torrent data handed over for preview in ParseView (name, data).
    @Published var pendingTorrent: (name: String, data: Data)?
    /// Tab the UI should switch to (0 home, 1 parse, 2 tasks, 3 me).
    @Published var requestedTab: Int?

    private let engines = EngineRegistry.shared
    private let fileManager = FileManager.default

    var documentsDirectory: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var downloadsDirectory: URL {
        documentsDirectory.appendingPathComponent("Downloads", isDirectory: true)
    }

    private var storeURL: URL {
        documentsDirectory.appendingPathComponent("tasks.json")
    }

    init() {
        try? fileManager.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        load()
        if let bitTorrent = engines.bitTorrent as? LibtorrentEngineAdapter {
            bitTorrent.onProgress = { [weak self] progress in
                Task { @MainActor in self?.applyProgress(progress) }
            }
            bitTorrent.onMetadata = { [weak self] metadata in
                Task { @MainActor in self?.applyMetadata(metadata) }
            }
        }
        if let ed2k = engines.ed2k as? Ed2kEngineAdapter {
            ed2k.onProgress = { [weak self] progress in
                Task { @MainActor in self?.applyProgress(progress) }
            }
            ed2k.onError = { [weak self] taskID, message in
                Task { @MainActor in
                    self?.update(taskID) { $0.lastError = message }
                }
            }
        }
    }

    // MARK: - Adding tasks

    /// Parses a pasted magnet/ed2k link and adds it as a task.
    /// Returns the created task, or throws a parse error for the UI to show.
    @discardableResult
    func addLink(_ raw: String, selectedFileIndexes: [Int]? = nil, autoStart: Bool = true) throws -> DownloadTask {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let task: DownloadTask
        if trimmed.lowercased().hasPrefix("magnet:") {
            task = .from(magnet: try MagnetLinkParser.parse(trimmed), raw: trimmed)
        } else if trimmed.lowercased().hasPrefix("ed2k://") {
            let link = try Ed2kLinkParser.parse(trimmed)
            guard link.kind == .file else {
                throw Ed2kParseError.malformed("只支持添加 ed2k 文件链接")
            }
            task = .from(ed2k: link, raw: trimmed)
        } else {
            throw LinkInputError.unrecognized
        }
        var stored = task
        stored.selectedFileIndexes = selectedFileIndexes
        tasks.insert(stored, at: 0)
        save()
        if autoStart { Task { await start(stored) } }
        return stored
    }

    /// Parses a .torrent file the user picked, copies it into Documents so
    /// the engine can reopen it later, and adds the task.
    @discardableResult
    func addTorrentFile(at url: URL) throws -> DownloadTask {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        return try addTorrent(data: data, fileName: url.lastPathComponent)
    }

    /// Adds a task from already-read .torrent data (parse preview flow),
    /// copying it into Documents so the engine can reopen it later.
    @discardableResult
    func addTorrent(data: Data, fileName: String,
                    selectedFileIndexes: [Int]? = nil,
                    autoStart: Bool = true) throws -> DownloadTask {
        let metainfo = try TorrentFileParser.parse(data)
        let torrentsDir = downloadsDirectory.appendingPathComponent("Torrents", isDirectory: true)
        try fileManager.createDirectory(at: torrentsDir, withIntermediateDirectories: true)
        let storedName = "\(metainfo.infoHashV1).torrent"
        try data.write(to: torrentsDir.appendingPathComponent(storedName), options: .atomic)
        var task = DownloadTask.from(torrent: metainfo, fileName: storedName)
        task.selectedFileIndexes = selectedFileIndexes
        tasks.insert(task, at: 0)
        save()
        if autoStart { Task { await start(task) } }
        return task
    }

    /// Updates which torrent files to download and pushes the choice to
    /// the BitTorrent engine (nil = all files).
    func setSelectedFiles(taskID: UUID, indexes: [Int]?) {
        update(taskID) { $0.selectedFileIndexes = indexes }
        if let adapter = engines.bitTorrent as? LibtorrentEngineAdapter {
            adapter.applyFileSelection(taskID: taskID, indexes: indexes)
        }
    }

    func task(id: UUID) -> DownloadTask? { tasks.first(where: { $0.id == id }) }

    // MARK: - Engine actions

    func start(_ task: DownloadTask) async {
        let engine = engines.engine(for: task.kind)
        do {
            try await engine.start(task: task, downloadDirectory: downloadsDirectory)
            update(task.id) { $0.status = .downloading; $0.lastError = nil }
        } catch {
            update(task.id) {
                $0.status = engine.isAvailable ? .failed : .waitingEngine
                $0.lastError = error.localizedDescription
            }
        }
    }

    func pause(_ task: DownloadTask) async {
        do {
            try await engines.engine(for: task.kind).pause(taskID: task.id)
            update(task.id) { $0.status = .paused }
        } catch {
            update(task.id) { $0.lastError = error.localizedDescription }
        }
    }

    func remove(_ task: DownloadTask, deleteFiles: Bool) async {
        try? await engines.engine(for: task.kind)
            .remove(taskID: task.id, deleteFiles: deleteFiles)
        tasks.removeAll { $0.id == task.id }
        save()
    }

    func applyProgress(_ progress: EngineProgress) {
        liveStats[progress.taskID] = progress
        update(progress.taskID) {
            $0.progress = progress.fractionComplete
            if let totalSize = progress.totalSize, totalSize > 0 {
                $0.totalSize = totalSize
            }
            if !progress.files.isEmpty {
                $0.files = Self.mergedFiles(existing: $0.files, reported: progress.files)
            }
            // Don't let a stale progress tick resurrect a paused task.
            if $0.status != .paused {
                $0.status = progress.fractionComplete >= 1 ? .completed : progress.state
            }
            if progress.fractionComplete > 0 { $0.lastError = nil }
        }
    }

    func applyMetadata(_ metadata: EngineMetadata) {
        update(metadata.taskID) {
            if metadata.totalSize > 0 { $0.totalSize = metadata.totalSize }
            if !metadata.files.isEmpty {
                $0.files = Self.mergedFiles(existing: $0.files, reported: metadata.files)
            }
        }
    }

    private static func mergedFiles(existing: [TaskFile],
                                    reported: [EngineFileInfo]) -> [TaskFile] {
        reported.map { info in
            var file = existing.first(where: { ($0.index ?? -1) == info.index })
                ?? TaskFile(index: info.index, path: info.path, length: info.length)
            file.index = info.index
            file.path = info.path
            file.length = info.length
            file.downloadedBytes = info.downloadedBytes
            return file
        }
    }

    /// Starts (if needed) and returns a local HTTP URL that AVPlayer can
    /// stream while the file is still downloading.
    func streamURL(for task: DownloadTask, file: TaskFile) async throws -> URL {
        await start(task)
        switch task.kind {
        case .magnet, .torrentFile:
            guard let adapter = engines.bitTorrent as? LibtorrentEngineAdapter else {
                throw EngineError.unsupportedTaskKind
            }
            return try adapter.streamURL(task: task, file: file)
        case .ed2k:
            guard let adapter = engines.ed2k as? Ed2kEngineAdapter else {
                throw EngineError.unsupportedTaskKind
            }
            return try adapter.streamURL(task: task, downloadDirectory: downloadsDirectory)
        }
    }

    // MARK: - Local files

    /// Media files already on disk under Documents/Downloads (downloaded by
    /// an engine, or copied in through the Files app thanks to file sharing).
    func localMediaFiles() -> [URL] {
        guard let enumerator = fileManager.enumerator(
            at: downloadsDirectory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        let mediaExtensions: Set<String> = [
            "mp4", "m4v", "mov", "mkv", "avi", "mp3", "m4a", "aac", "flac", "wav"
        ]
        return enumerator.compactMap { item in
            guard let url = item as? URL,
                  mediaExtensions.contains(url.pathExtension.lowercased())
            else { return nil }
            return url
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: - Storage / cleanup

    /// Total bytes under Documents/Downloads (downloaded files + .torrent copies).
    func downloadsSize() -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: downloadsDirectory, includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    func clearCompletedTasks() {
        tasks.removeAll { $0.status == .completed }
        save()
    }

    /// Deletes downloaded payload files (keeps task records and .torrent
    /// copies so tasks can be restarted). Callers should pause first.
    func clearDownloadedFiles() {
        let torrentsDir = downloadsDirectory.appendingPathComponent("Torrents", isDirectory: true)
        let items = (try? fileManager.contentsOfDirectory(
            at: downloadsDirectory, includingPropertiesForKeys: nil)) ?? []
        for item in items where item.standardizedFileURL != torrentsDir.standardizedFileURL {
            try? fileManager.removeItem(at: item)
        }
        for index in tasks.indices where tasks[index].status == .completed {
            tasks[index].status = .paused
            tasks[index].progress = 0
            for fileIndex in tasks[index].files.indices {
                tasks[index].files[fileIndex].downloadedBytes = 0
            }
        }
        save()
    }

    // MARK: - Persistence

    private func update(_ id: UUID, mutate: (inout DownloadTask) -> Void) {
        guard let index = tasks.firstIndex(where: { $0.id == id }) else { return }
        mutate(&tasks[index])
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([DownloadTask].self, from: data)
        else { return }
        tasks = decoded
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(tasks) else { return }
        try? data.write(to: storeURL, options: .atomic)
    }
}

enum LinkInputError: LocalizedError {
    case unrecognized

    var errorDescription: String? {
        "无法识别的链接：请粘贴 magnet: 或 ed2k:// 链接"
    }
}
