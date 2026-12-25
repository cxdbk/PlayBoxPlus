import Foundation

/// Abstraction over a P2P download engine (BitTorrent or ed2k).
///
/// The app ships with parsing, task management and playback fully working.
/// Peer-to-peer transfer is done by real engines:
/// - BitTorrent: libtorrent-rasterbar, bridged through `LibtorrentBridge`
///   (see `docs/ENGINE_INTEGRATION.md` and `scripts/build-libtorrent-ios.sh`).
/// - ed2k: clean-room Swift protocol layer in `App/Engine/Ed2k/`
///   (server source lookup + direct peer transfer; no Kad/LowID yet).
protocol DownloadEngine: AnyObject {
    var kind: TaskKind { get }
    var displayName: String { get }
    var isAvailable: Bool { get }
    /// Human-readable reason when `isAvailable` is false.
    var unavailableReason: String? { get }

    func start(task: DownloadTask, downloadDirectory: URL) async throws
    func pause(taskID: UUID) async throws
    func resume(taskID: UUID) async throws
    func remove(taskID: UUID, deleteFiles: Bool) async throws
}

enum EngineError: LocalizedError {
    case notLinked(engine: String, reason: String)
    case unsupportedTaskKind

    var errorDescription: String? {
        switch self {
        case .notLinked(let engine, let reason):
            return "\(engine) 引擎尚未链接：\(reason)"
        case .unsupportedTaskKind:
            return "该引擎不支持这类任务"
        }
    }
}

/// Progress callback an engine implementation should invoke; the store
/// subscribes and persists updates.
struct EngineProgress {
    var taskID: UUID
    var fractionComplete: Double
    var downloadedBytes: Int64
    var downloadRate: Int64 // bytes/sec
    var uploadRate: Int64
    var peers: Int
    var seeds: Int
    var state: TaskStatus
    /// Per-file progress once metadata is known (empty before that).
    var files: [EngineFileInfo] = []
    var totalSize: Int64?
}

/// One file inside a task, as reported by an engine.
struct EngineFileInfo {
    var index: Int
    var path: String
    var length: Int64
    var downloadedBytes: Int64
}

/// Torrent metadata arrival (magnet links only reveal their file list
/// after connecting to peers).
struct EngineMetadata {
    var taskID: UUID
    var name: String
    var totalSize: Int64
    var files: [EngineFileInfo]
}

final class EngineRegistry {
    static let shared = EngineRegistry()

    let bitTorrent: DownloadEngine
    let ed2k: DownloadEngine

    private init() {
        bitTorrent = LibtorrentEngineAdapter()
        ed2k = Ed2kEngineAdapter()
    }

    func engine(for kind: TaskKind) -> DownloadEngine {
        switch kind {
        case .magnet, .torrentFile: return bitTorrent
        case .ed2k: return ed2k
        }
    }
}
