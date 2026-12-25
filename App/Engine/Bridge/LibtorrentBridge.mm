#import "LibtorrentBridge.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include <libtorrent/add_torrent_params.hpp>
#include <libtorrent/alert_types.hpp>
#include <libtorrent/error_code.hpp>
#include <libtorrent/load_torrent.hpp>
#include <libtorrent/magnet_uri.hpp>
#include <libtorrent/session.hpp>
#include <libtorrent/session_params.hpp>
#include <libtorrent/settings_pack.hpp>
#include <libtorrent/torrent_flags.hpp>
#include <libtorrent/download_priority.hpp>
#include <libtorrent/file_storage.hpp>
#include <libtorrent/torrent_handle.hpp>
#include <libtorrent/torrent_info.hpp>
#include <libtorrent/torrent_status.hpp>
#include <libtorrent/version.hpp>

namespace lt = libtorrent;

namespace {

NSError *BridgeError(NSString *message, NSInteger code = 1) {
    return [NSError errorWithDomain:@"PlayBoxPlus.LibtorrentBridge"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

NSError *BridgeErrorFromCode(lt::error_code const &ec) {
    NSString *message = [NSString stringWithUTF8String:ec.message().c_str()];
    return BridgeError(message ?: @"libtorrent error", ec.value());
}

NSDictionary *MetadataDict(NSString *taskID,
                           std::shared_ptr<const lt::torrent_info> const &ti) {
    lt::file_storage const &files = ti->layout();
    NSMutableArray *fileList = [NSMutableArray array];
    for (lt::file_index_t i{0}; i < lt::file_index_t{files.num_files()}; ++i) {
        if (files.pad_file_at(i)) continue;
        [fileList addObject:@{
            @"index" : @((int)i),
            @"path" : [NSString stringWithUTF8String:files.file_path(i).c_str()] ?: @"",
            @"length" : @(files.file_size(i)),
        }];
    }
    return @{
        @"taskID" : taskID,
        @"name" : [NSString stringWithUTF8String:ti->name().c_str()] ?: @"",
        @"totalSize" : @(ti->total_size()),
        @"files" : fileList,
    };
}

// Piece range [first, last] covering a byte range inside one file.
bool PieceRangeForFileRange(std::shared_ptr<const lt::torrent_info> const &ti,
                            lt::file_index_t fileIndex,
                            std::int64_t offset, std::int64_t length,
                            lt::piece_index_t &first,
                            lt::piece_index_t &last) {
    std::int64_t const fileSize = ti->layout().file_size(fileIndex);
    if (fileSize <= 0 || offset >= fileSize) return false;
    std::int64_t const begin = std::max<std::int64_t>(0, offset);
    std::int64_t const end =
        std::min(fileSize - 1, begin + std::max<std::int64_t>(1, length) - 1);
    first = ti->map_file(fileIndex, begin, 1).piece;
    last = ti->map_file(fileIndex, end, 1).piece;
    return true;
}

} // namespace

@interface LibtorrentBridge () {
    std::unique_ptr<lt::session> _session;
    std::mutex _mutex;
    std::unordered_map<std::string, lt::torrent_handle> _handles;
    std::unordered_set<std::string> _metadataSent;
    std::unordered_map<std::string, std::unordered_set<int>> _fileSelections;
    std::string _downloadDirectory;
    std::thread _alertThread;
    std::atomic<bool> _alertThreadRunning;
}
- (void)alertLoop;
- (BOOL)addParams:(lt::add_torrent_params)params
           taskID:(NSString *)taskID
            error:(NSError **)error;
- (lt::torrent_handle)handleForTaskID:(NSString *)taskID;
- (void)emitMetadataIfNeededForTaskID:(NSString *)taskID
                               handle:(lt::torrent_handle)handle;
- (void)applyFileSelectionForTaskID:(NSString *)taskID
                             handle:(lt::torrent_handle)handle;
@end

@implementation LibtorrentBridge

+ (BOOL)isLinked {
    return YES;
}

+ (NSString *)unavailableReason {
    return nil;
}

+ (instancetype)sharedBridge {
    static LibtorrentBridge *shared;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[LibtorrentBridge alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _alertThreadRunning.store(false);
    }
    return self;
}

- (BOOL)startSessionWithDownloadDirectory:(NSString *)directory
                                    error:(NSError **)error {
    if (directory.length == 0) {
        if (error) *error = BridgeError(@"下载目录为空");
        return NO;
    }

    NSError *createError = nil;
    [[NSFileManager defaultManager] createDirectoryAtPath:directory
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:&createError];
    if (createError) {
        if (error) *error = createError;
        return NO;
    }

    std::lock_guard<std::mutex> lock(_mutex);
    _downloadDirectory = directory.UTF8String;
    if (_session) {
        return YES;
    }

    try {
        lt::settings_pack pack;
        pack.set_str(lt::settings_pack::user_agent,
                     "PlayBoxPlus/1.0.0 libtorrent/" LIBTORRENT_VERSION);
        pack.set_int(lt::settings_pack::alert_mask,
                     lt::alert_category::error
                         | lt::alert_category::status
                         | lt::alert_category::storage
                         | lt::alert_category::tracker
                         | lt::alert_category::port_mapping);
        pack.set_bool(lt::settings_pack::enable_dht, true);
        pack.set_bool(lt::settings_pack::enable_lsd, true);
        pack.set_bool(lt::settings_pack::enable_upnp, true);
        pack.set_bool(lt::settings_pack::enable_natpmp, true);
        pack.set_bool(lt::settings_pack::enable_incoming_tcp, true);
        pack.set_bool(lt::settings_pack::enable_outgoing_tcp, true);
        pack.set_bool(lt::settings_pack::enable_incoming_utp, true);
        pack.set_bool(lt::settings_pack::enable_outgoing_utp, true);
        // Random listen port: avoids clashing with anything else on the
        // device; UPnP/NAT-PMP mapping still applies to the chosen port.
        pack.set_str(lt::settings_pack::listen_interfaces, "0.0.0.0:0,[::]:0");
        pack.set_int(lt::settings_pack::connections_limit, 500);
        pack.set_int(lt::settings_pack::active_downloads, 100);
        pack.set_int(lt::settings_pack::active_limit, 100);
        pack.set_int(lt::settings_pack::unchoke_slots_limit, -1);
        pack.set_bool(lt::settings_pack::allow_multiple_connections_per_ip, true);
        pack.set_int(lt::settings_pack::peer_connect_timeout, 15);
        pack.set_int(lt::settings_pack::request_timeout, 60);
        pack.set_str(lt::settings_pack::dht_bootstrap_nodes,
                     "dht.libtorrent.org:25401,"
                     "router.bittorrent.com:6881,"
                     "dht.transmissionbt.com:6881");

        lt::session_params params;
        params.settings = pack;
        _session = std::make_unique<lt::session>(params);
    } catch (std::exception const &e) {
        if (error) {
            *error = BridgeError([NSString stringWithUTF8String:e.what()]
                                     ?: @"libtorrent session 创建失败");
        }
        return NO;
    }

    if (!_alertThreadRunning.exchange(true)) {
        // The bridge is a process-wide singleton and the session is never
        // torn down, so the alert thread can safely outlive this call.
        _alertThread = std::thread([self] { [self alertLoop]; });
        _alertThread.detach();
    }
    return YES;
}

- (BOOL)addParams:(lt::add_torrent_params)params
           taskID:(NSString *)taskID
            error:(NSError **)error {
    std::lock_guard<std::mutex> lock(_mutex);
    if (!_session) {
        if (error) *error = BridgeError(@"libtorrent session 尚未启动");
        return NO;
    }

    std::string const key = taskID.UTF8String ?: "";
    auto existing = _handles.find(key);
    if (existing != _handles.end() && existing->second.is_valid()) {
        // Re-starting an already-added task (e.g. resume after pause):
        // just make sure it is running again.
        existing->second.set_flags(lt::torrent_flags::auto_managed);
        existing->second.resume();
        return YES;
    }

    // Many magnets carry no tracker at all and DHT alone is often slow
    // or blocked on mobile networks, so add well-known public trackers
    // (skipped for private torrents, which must not announce publicly).
    bool const isPrivate = params.ti && params.ti->priv();
    if (!isPrivate) {
        static const char *kPublicTrackers[] = {
            "udp://tracker.opentrackr.org:1337/announce",
            "udp://open.tracker.cl:1337/announce",
            "udp://tracker.openbittorrent.com:6969/announce",
            "udp://open.demonii.com:1337/announce",
            "udp://exodus.desync.com:6969/announce",
            "udp://tracker.moeking.me:6969/announce",
            "udp://tracker.bitsearch.to:1337/announce",
            "udp://tracker.torrent.eu.org:451/announce",
            "https://tracker.tamersunion.org:443/announce",
            "https://tracker.lilithraws.org:443/announce",
            "udp://open.stealth.si:80/announce",
            "udp://tracker.therarbg.to:6969/announce",
        };
        for (const char *tracker : kPublicTrackers) {
            std::string url(tracker);
            if (std::find(params.trackers.begin(), params.trackers.end(), url)
                    == params.trackers.end()) {
                params.trackers.push_back(url);
                params.tracker_tiers.push_back(0);
            }
        }
    }

    params.save_path = _downloadDirectory;
    params.storage_mode = lt::storage_mode_sparse;
    params.flags &= ~lt::torrent_flags::paused;
    params.flags |= lt::torrent_flags::auto_managed
        | lt::torrent_flags::update_subscribe;

    lt::error_code ec;
    lt::torrent_handle handle = _session->add_torrent(params, ec);
    if (ec || !handle.is_valid()) {
        if (error) {
            *error = ec ? BridgeErrorFromCode(ec)
                        : BridgeError(@"添加 torrent 失败");
        }
        return NO;
    }
    _handles[key] = handle;
    handle.resume();
    [self applyFileSelectionForTaskID:taskID handle:handle];
    // .torrent tasks already have metadata; magnet tasks emit later from
    // the alert loop once metadata exchange completes.
    [self emitMetadataIfNeededForTaskID:taskID handle:handle];
    return YES;
}

- (BOOL)addMagnetURI:(NSString *)magnetURI
              taskID:(NSString *)taskID
               error:(NSError **)error {
    lt::error_code ec;
    lt::add_torrent_params params =
        lt::parse_magnet_uri(magnetURI.UTF8String ?: "", ec);
    if (ec) {
        if (error) *error = BridgeErrorFromCode(ec);
        return NO;
    }
    return [self addParams:std::move(params) taskID:taskID error:error];
}

- (BOOL)addTorrentFileAtPath:(NSString *)path
                      taskID:(NSString *)taskID
                       error:(NSError **)error {
    lt::error_code ec;
    lt::add_torrent_params params = lt::load_torrent_file(
        path.UTF8String ?: "", ec, lt::load_torrent_limits{});
    if (ec) {
        if (error) *error = BridgeErrorFromCode(ec);
        return NO;
    }
    return [self addParams:std::move(params) taskID:taskID error:error];
}

// Caller may or may not hold _mutex; this helper only reads the
// selection map and calls into libtorrent (thread-safe handle API).
- (void)applyFileSelectionForTaskID:(NSString *)taskID
                             handle:(lt::torrent_handle)handle {
    if (!handle.is_valid()) return;
    auto ti = handle.torrent_file();
    if (!ti || !ti->is_loaded()) return;
    std::string const key = taskID.UTF8String ?: "";
    auto it = _fileSelections.find(key);
    int const count = ti->layout().num_files();
    std::vector<lt::download_priority_t> priorities;
    priorities.reserve(count);
    for (int i = 0; i < count; ++i) {
        bool const selected = (it == _fileSelections.end())
            || it->second.count(i) > 0;
        priorities.push_back(selected ? lt::default_priority
                                      : lt::dont_download);
    }
    handle.prioritize_files(priorities);
}

- (void)setFilePrioritiesForTaskID:(NSString *)taskID
                   selectedIndexes:(NSArray<NSNumber *> *)selectedIndexes {
    lt::torrent_handle handle;
    {
        std::lock_guard<std::mutex> lock(_mutex);
        std::string const key = taskID.UTF8String ?: "";
        if (selectedIndexes == nil) {
            _fileSelections.erase(key);
        } else {
            std::unordered_set<int> selection;
            for (NSNumber *index in selectedIndexes) {
                selection.insert(index.intValue);
            }
            _fileSelections[key] = selection;
        }
        auto it = _handles.find(key);
        if (it != _handles.end()) handle = it->second;
    }
    if (handle.is_valid()) {
        [self applyFileSelectionForTaskID:taskID handle:handle];
    }
}

- (void)pauseTaskWithID:(NSString *)taskID {
    std::lock_guard<std::mutex> lock(_mutex);
    auto it = _handles.find(taskID.UTF8String ?: "");
    if (it == _handles.end() || !it->second.is_valid()) return;
    // Auto-managed torrents get resumed by the queue, so clear that first.
    it->second.unset_flags(lt::torrent_flags::auto_managed);
    it->second.pause();
}

- (void)resumeTaskWithID:(NSString *)taskID {
    std::lock_guard<std::mutex> lock(_mutex);
    auto it = _handles.find(taskID.UTF8String ?: "");
    if (it == _handles.end() || !it->second.is_valid()) return;
    it->second.set_flags(lt::torrent_flags::auto_managed);
    it->second.resume();
}

- (void)removeTaskWithID:(NSString *)taskID deleteFiles:(BOOL)deleteFiles {
    std::lock_guard<std::mutex> lock(_mutex);
    auto it = _handles.find(taskID.UTF8String ?: "");
    if (it == _handles.end()) return;
    if (_session && it->second.is_valid()) {
        _session->remove_torrent(
            it->second,
            deleteFiles ? lt::session_handle::delete_files
                        : lt::remove_flags_t{});
    }
    _handles.erase(it);
    _metadataSent.erase(taskID.UTF8String ?: "");
    _fileSelections.erase(taskID.UTF8String ?: "");
}

// Caller must hold _mutex (guards _metadataSent).
- (void)emitMetadataIfNeededForTaskID:(NSString *)taskID
                               handle:(lt::torrent_handle)handle {
    std::string const key = taskID.UTF8String ?: "";
    if (_metadataSent.count(key) || !handle.is_valid()) return;
    auto ti = handle.torrent_file();
    if (!ti || !ti->is_loaded()) return;
    _metadataSent.insert(key);
    [self applyFileSelectionForTaskID:taskID handle:handle];
    auto handler = self.metadataHandler;
    if (handler) handler(MetadataDict(taskID, ti));
}

- (lt::torrent_handle)handleForTaskID:(NSString *)taskID {
    std::lock_guard<std::mutex> lock(_mutex);
    auto it = _handles.find(taskID.UTF8String ?: "");
    if (it == _handles.end()) return lt::torrent_handle{};
    return it->second;
}

- (NSDictionary *)prepareStreamingForTaskID:(NSString *)taskID
                                  fileIndex:(NSInteger)fileIndex
                                      error:(NSError **)error {
    lt::torrent_handle handle = [self handleForTaskID:taskID];
    if (!handle.is_valid()) {
        if (error) *error = BridgeError(@"任务尚未开始下载，请先开始下载");
        return nil;
    }
    auto ti = handle.torrent_file();
    if (!ti || !ti->is_loaded()) {
        if (error) *error = BridgeError(@"元数据尚未到达，连接 peer 后再试在线播放");
        return nil;
    }
    lt::file_storage const &files = ti->layout();
    if (fileIndex < 0 || fileIndex >= files.num_files()) {
        if (error) *error = BridgeError(@"文件序号无效");
        return nil;
    }
    lt::file_index_t const idx{(int)fileIndex};
    std::int64_t const fileSize = files.file_size(idx);

    std::string savePath;
    {
        std::lock_guard<std::mutex> lock(_mutex);
        savePath = _downloadDirectory;
    }
    std::string const fullPath = files.file_path(idx, savePath);

    // Sequential download from the start of this file, head+tail pieces
    // at top priority with deadlines (MP4 moov may live at the tail).
    lt::piece_index_t first, last;
    if (PieceRangeForFileRange(ti, idx, 0, fileSize, first, last)) {
        handle.set_sequential_range(first, last);
        std::vector<std::pair<lt::piece_index_t, lt::download_priority_t>> prio;
        int deadline = 0;
        int const firstInt = (int)first;
        int const lastInt = (int)last;
        for (int i = firstInt; i <= lastInt && i < firstInt + 16; ++i) {
            lt::piece_index_t const piece{i};
            prio.emplace_back(piece, lt::top_priority);
            if (!handle.have_piece(piece)) {
                handle.set_piece_deadline(piece, deadline);
                deadline += 100;
            }
        }
        for (int i = lastInt; i >= firstInt && i > lastInt - 8; --i) {
            lt::piece_index_t const piece{i};
            prio.emplace_back(piece, lt::top_priority);
            if (!handle.have_piece(piece)) {
                handle.set_piece_deadline(piece, deadline);
                deadline += 100;
            }
        }
        handle.prioritize_pieces(prio);
    }
    handle.resume();
    return @{
        @"filePath" : [NSString stringWithUTF8String:fullPath.c_str()] ?: @"",
        @"fileSize" : @(fileSize),
        @"index" : @(fileIndex),
    };
}

- (BOOL)isRangeAvailableForTaskID:(NSString *)taskID
                        fileIndex:(NSInteger)fileIndex
                           offset:(int64_t)offset
                           length:(int64_t)length {
    lt::torrent_handle handle = [self handleForTaskID:taskID];
    if (!handle.is_valid()) return NO;
    auto ti = handle.torrent_file();
    if (!ti || !ti->is_loaded()) return NO;
    if (fileIndex < 0 || fileIndex >= ti->layout().num_files()) return NO;
    lt::piece_index_t first, last;
    if (!PieceRangeForFileRange(ti, lt::file_index_t{(int)fileIndex},
                                offset, length, first, last)) {
        return NO;
    }
    for (int i = (int)first; i <= (int)last; ++i) {
        if (!handle.have_piece(lt::piece_index_t{i})) return NO;
    }
    return YES;
}

- (void)prioritizeRangeForTaskID:(NSString *)taskID
                       fileIndex:(NSInteger)fileIndex
                          offset:(int64_t)offset
                          length:(int64_t)length {
    lt::torrent_handle handle = [self handleForTaskID:taskID];
    if (!handle.is_valid()) return;
    auto ti = handle.torrent_file();
    if (!ti || !ti->is_loaded()) return;
    if (fileIndex < 0 || fileIndex >= ti->layout().num_files()) return;
    lt::file_index_t const idx{(int)fileIndex};
    lt::piece_index_t first, fileLast;
    if (!PieceRangeForFileRange(ti, idx, offset, length, first, fileLast)) return;
    lt::piece_index_t windowLast, dummy;
    PieceRangeForFileRange(ti, idx, offset,
                           std::max<std::int64_t>(length, 8 * 1024 * 1024),
                           dummy, windowLast);
    // Sequential window follows the playhead (handles seeks).
    lt::piece_index_t rangeFirst, rangeLast;
    if (PieceRangeForFileRange(ti, idx, offset,
                               ti->layout().file_size(idx) - offset,
                               rangeFirst, rangeLast)) {
        handle.set_sequential_range(rangeFirst, rangeLast);
    }
    int deadline = 0;
    for (int i = (int)first; i <= (int)windowLast; ++i) {
        lt::piece_index_t const piece{i};
        handle.piece_priority(piece, lt::top_priority);
        if (!handle.have_piece(piece)) {
            handle.set_piece_deadline(piece, deadline);
            deadline += 100;
        }
    }
}

- (void)alertLoop {
    auto lastPost = std::chrono::steady_clock::now();
    while (_alertThreadRunning.load()) {
        lt::session *session = nullptr;
        {
            std::lock_guard<std::mutex> lock(_mutex);
            session = _session.get();
        }
        if (!session) {
            std::this_thread::sleep_for(std::chrono::milliseconds(200));
            continue;
        }

        // Return type differs across ABI versions; we only need the wait.
        (void)session->wait_for_alert(std::chrono::milliseconds(500));

        auto const now = std::chrono::steady_clock::now();
        if (now - lastPost >= std::chrono::seconds(1)) {
            session->post_torrent_updates();
            lastPost = now;
        }

        std::vector<lt::alert *> alerts;
        session->pop_alerts(&alerts);
        for (lt::alert const *alert : alerts) {
            auto const *update = lt::alert_cast<lt::state_update_alert>(alert);
            if (!update) continue;

            // Copy the handler once; it is an atomic copy property.
            auto handler = self.progressHandler;

            for (lt::torrent_status const &status : update->status) {
                NSString *taskID = nil;
                {
                    std::lock_guard<std::mutex> lock(_mutex);
                    for (auto const &entry : _handles) {
                        if (entry.second == status.handle) {
                            taskID = [NSString
                                stringWithUTF8String:entry.first.c_str()];
                            break;
                        }
                    }
                }
                if (!taskID) continue;

                {
                    std::lock_guard<std::mutex> lock(_mutex);
                    [self emitMetadataIfNeededForTaskID:taskID
                                                 handle:status.handle];
                }
                if (!handler) continue;

                double const fraction =
                    status.is_finished ? 1.0 : status.progress;
                NSMutableDictionary *progress = [@{
                    @"taskID" : taskID,
                    @"fractionComplete" : @(fraction),
                    @"downloadedBytes" : @(status.total_done),
                    @"downloadRate" : @(status.download_rate),
                    @"uploadRate" : @(status.upload_rate),
                    @"peers" : @(status.num_peers),
                    @"seeds" : @(status.num_seeds),
                } mutableCopy];
                if (auto ti = status.handle.torrent_file();
                    ti && ti->is_loaded()) {
                    std::vector<std::int64_t> fileProgress;
                    status.handle.file_progress(
                        fileProgress,
                        lt::torrent_handle::piece_granularity);
                    lt::file_storage const &files = ti->layout();
                    NSMutableArray *fileList = [NSMutableArray array];
                    for (lt::file_index_t i{0};
                         i < lt::file_index_t{files.num_files()}; ++i) {
                        if (files.pad_file_at(i)) continue;
                        std::int64_t done = 0;
                        if ((int)i < (int)fileProgress.size()) {
                            done = fileProgress[(int)i];
                        }
                        [fileList addObject:@{
                            @"index" : @((int)i),
                            @"path" : [NSString stringWithUTF8String:
                                           files.file_path(i).c_str()] ?: @"",
                            @"length" : @(files.file_size(i)),
                            @"downloadedBytes" : @(done),
                        }];
                    }
                    progress[@"files"] = fileList;
                    progress[@"totalSize"] = @(ti->total_size());
                }
                handler(progress);
            }
        }
    }
}

@end
