#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Objective-C interface to the libtorrent-rasterbar C++ engine.
///
/// `LibtorrentBridge.mm` owns an `lt::session`, adds magnet/torrent
/// handles, and forwards `lt::alert` progress to the progress handler
/// below. The native library is built by
/// `scripts/build-libtorrent-ios.sh` into `Vendor/Libtorrent.xcframework`
/// (libtorrent + OpenSSL, static) and linked from `project.yml` together
/// with `SystemConfiguration.framework`; see docs/ENGINE_INTEGRATION.md.
///
/// The interface is intentionally small: session lifecycle, add/pause/resume/
/// remove, and a progress callback. Everything else (DHT, trackers, uTP,
/// metadata exchange) is libtorrent's job.
@interface LibtorrentBridge : NSObject

/// YES when a real libtorrent implementation is linked into the app.
+ (BOOL)isLinked;

/// Why the engine is unavailable, when `isLinked` is NO.
+ (nullable NSString *)unavailableReason;

+ (instancetype)sharedBridge;

/// Called roughly once per second per active torrent once implemented.
/// Keys: taskID (NSString), fractionComplete (NSNumber double),
/// downloadedBytes, downloadRate, uploadRate, peers, seeds (NSNumber).
@property (nonatomic, copy, nullable) void (^progressHandler)(NSDictionary<NSString *, id> *progress);

/// Called when torrent metadata becomes available (magnet metadata
/// exchange finished, or a .torrent file was added). Keys: taskID, name,
/// totalSize, files (array of {index, path, length}).
@property (nonatomic, copy, nullable) void (^metadataHandler)(NSDictionary<NSString *, id> *metadata);

- (BOOL)startSessionWithDownloadDirectory:(NSString *)directory
                                    error:(NSError **)error;
- (BOOL)addMagnetURI:(NSString *)magnetURI
              taskID:(NSString *)taskID
               error:(NSError **)error;
- (BOOL)addTorrentFileAtPath:(NSString *)path
                      taskID:(NSString *)taskID
                       error:(NSError **)error;
/// Restricts downloading to the given file indexes (nil = all files).
/// Remembered and applied when magnet metadata arrives.
- (void)setFilePrioritiesForTaskID:(NSString *)taskID
                   selectedIndexes:(nullable NSArray<NSNumber *> *)selectedIndexes;
- (void)pauseTaskWithID:(NSString *)taskID;
- (void)resumeTaskWithID:(NSString *)taskID;
- (void)removeTaskWithID:(NSString *)taskID deleteFiles:(BOOL)deleteFiles;

/// Streaming (play while downloading): prepares sequential download for
/// one file inside the torrent and returns {filePath, fileSize, index}.
/// Prioritises the head pieces (container headers) and tail pieces (MP4
/// moov atom is often at the end). Fails if metadata has not arrived yet.
- (nullable NSDictionary<NSString *, id> *)prepareStreamingForTaskID:(NSString *)taskID
                                                           fileIndex:(NSInteger)fileIndex
                                                               error:(NSError **)error;

/// YES when every piece covering [offset, offset+length) of the file is
/// downloaded and hash-checked, i.e. safe to read from disk.
- (BOOL)isRangeAvailableForTaskID:(NSString *)taskID
                        fileIndex:(NSInteger)fileIndex
                           offset:(int64_t)offset
                           length:(int64_t)length;

/// Moves the sequential-download window / piece deadlines to cover the
/// given file range (called by the local HTTP server as AVPlayer reads
/// and seeks).
- (void)prioritizeRangeForTaskID:(NSString *)taskID
                       fileIndex:(NSInteger)fileIndex
                          offset:(int64_t)offset
                          length:(int64_t)length;

@end

NS_ASSUME_NONNULL_END
