// DownloadPipeline.xm - gets uYou's downloads working on modern YouTube.
//
// Two sources, tried in order for each DownloadItem uYou creates:
//  1. innertube: a plain stream URL swapped into uYou's own download task
//     (works only while YouTube still returns URLs for our client context).
//  2. SABR (UYTSABR.xm): YouTube 21.29+ returns no URL at all, so the tracks
//     are pulled over YouTube's own streaming protocol, placed exactly where
//     uYou's temp files go, and uYou's NATIVE completion takes over from
//     there (merge via its built-in FFmpeg, DB row, thumbnail, cleanup).
//
// Everything about uYou's internals below was read from uYou.dylib 3.0.4
// (otool + disassembly), not guessed:
//   uYouItem.filePath   = Documents/uYou/Downloaded/<downloadIdentifier>.(type==0 ? m4a : mp4)
//   uYouItem.path       = <downloadIdentifier>.(m4a|mp4)   (DB `path` column)
//   uYouItem.tmpVideoPath / tmpAudioPath = .../uYou/<id>_Video.<videoFormat> / _Audio.<audioFormat>
//   uYouItem.isMP4      = [videoFormat isEqualToString:@"mp4"]
//   uYouItem.isDownloadFinished = tmpAudioPath exists && (type==0 || tmpVideoPath exists)
//   downloadIdentifier  = <videoID>_<UUID>; legs are "<id>_Audio" and "<id>_Video" (none if type==0)
//   leg completion (createDownloadTask's block): status=2, then if isDownloadFinished
//     type!=0 -> [DownloadsManager mergeAudioWithVideoForDownloadItem:]   (ffmpeg -c copy -> tmpMP4Path)
//     type==0 -> [DownloadsManager addMetadataToAudioForDownloadItem:]
//     then executeCallback:: moves tmpMP4Path -> filePath, inserts the DB row,
//     writes the thumbnail, calls deleteUYouItem: (removes the Downloading row
//     and the legs' temp files) and posts com.miro.uyou_reloadDownloadedVC.
//   DownloadedVC playVideo: -> [PlayerManager playVideoAtPath:Documents/uYou/Downloaded/<DB path>]
//     which silently does nothing when that file doesn't exist.
//   DownloadedVC play:      -> [PlayerManager playSongAtPath:] (uYou's audio player, by design)

#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <MediaPlayer/MediaPlayer.h>
#import "YTSigDecipher.h"
#import "UYTSABR.h"
#import "UYTDownloadsDB.h"
#import "UYTMediaKit.h"
#import "UYTLog.h"

@interface DownloadsManager : NSObject
+ (instancetype)sharedInstance;
- (NSMutableArray *)downloadItemsArray;
- (void)setDownloadingItems;
- (void)mergeAudioWithVideoForDownloadItem:(id)item;
- (void)addMetadataToAudioForDownloadItem:(id)item;
- (void)deleteUYouItem:(id)item;
- (void)showHUDMessageWithText:(id)text;
@end

@interface AFHTTPSessionManager : NSObject
- (NSURLSessionDownloadTask *)downloadTaskWithRequest:(NSURLRequest *)request
                                             progress:(void (^)(NSProgress *progress))progressPtr
                                          destination:(NSURL *(^)(NSURL *targetPath, NSURLResponse *response))destination
                                    completionHandler:(void (^)(NSURLResponse *response, NSURL *filePath, NSError *error))completionHandler;
@end

@interface DownloadItem : NSObject
@property (nonatomic, strong) NSString *videoID;
@property (nonatomic, strong) NSString *filePath;
- (void)setRemoteURL:(NSURL *)url;
- (void)createDownloadTask;
- (void)resumeDownloadTask;
@end

@interface DownloadingCell : UITableViewCell
- (void)updateProgressForInfoButton:(id)button downloadItem:(id)downloadItem;
@end

@interface PlayerManager : NSObject
- (void)playVideoAtPath:(NSString *)path forVC:(id)vc;
@end

#pragma mark - Small KVC helpers (uYou's classes are private; every access is guarded)

static id UYTGet(id obj, NSString *key) {
    if (!obj) return nil;
    @try { return [obj valueForKey:key]; } @catch (NSException *e) { return nil; }
}
static void UYTSet(id obj, NSString *key, id value) {
    if (!obj) return;
    @try { [obj setValue:value forKey:key]; } @catch (NSException *e) {
        UYTLog(@"[UYTPipeline] KVC set %@ failed on %@: %@", key, [obj class], e.reason);
    }
}

// Marks DownloadItems whose download SABR is driving (no NSURLSession task).
static char kUYTSABRDrivenKey;

static void UYTPostProgress(id leg) {
    [[NSNotificationCenter defaultCenter] postNotificationName:@"downloadProgressChangedNotification" object:leg];
}

// Shows the reason on the Downloading row the same way uYou shows its own
// errors (status 6 + error), instead of an opaque -1002.
static void UYTFailLeg(id leg, NSString *reason) {
    UYTLog(@"[UYTPipeline] FAIL %@: %@", UYTGet(leg, @"downloadIdentifier"), reason);
    NSError *err = [NSError errorWithDomain:@"uYouEnhanced" code:1 userInfo:@{NSLocalizedDescriptionKey: reason ?: @"Download failed"}];
    UYTSet(leg, @"error", err);
    UYTSet(leg, @"status", @6);
    UYTPostProgress(leg);
}

// Fallback thumbnail writer: uYou writes uYouItem.image to thumbnailPath,
// but image is nil when its own SDWebImage fetch failed, and the player then
// crashed in -[MPMediaItemArtwork initWithImage:] (on-device .ips).
static void UYTSaveThumbnail(id uyouItem, NSString *vid) {
    NSString *thumbPath = UYTGet(uyouItem, @"thumbnailPath");
    if (!thumbPath.length || [[NSFileManager defaultManager] fileExistsAtPath:thumbPath]) return;
    void (^write)(UIImage *) = ^(UIImage *img) {
        [[NSFileManager defaultManager] createDirectoryAtPath:thumbPath.stringByDeletingLastPathComponent
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        BOOL ok = [UIImagePNGRepresentation(img) writeToFile:thumbPath atomically:YES];
        UYTLog(@"[UYTPipeline] thumbnail for %@ written=%d", vid, ok);
    };
    UIImage *image = UYTGet(uyouItem, @"image");
    if ([image isKindOfClass:[UIImage class]]) { write(image); return; }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg", vid]];
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        UIImage *img = data ? [UIImage imageWithData:data] : nil;
        if (img) write(img); else UYTLog(@"[UYTPipeline] thumbnail fetch failed for %@: %@", vid, err);
    }] resume];
}

static NSString * const UYTInnertubeURL = @"https://www.youtube.com/youtubei/v1/player?key=AIzaSyB-63vPrdThhKuerbB2N_l7Kwwcxj6yUAc";
static NSString * const UYTClientVersion = @"19.45.1";

@interface UYTStreamFormat : NSObject
@property (nonatomic, copy) NSString *url;
@property (nonatomic, assign) NSInteger itag;
@property (nonatomic, copy) NSString *mimeType;   // e.g. "video/mp4"
@property (nonatomic, assign) BOOL hasVideo;
@property (nonatomic, assign) BOOL hasAudio;
@property (nonatomic, assign) long long bitrate;
@property (nonatomic, copy) NSString *qualityLabel;
@end

@implementation UYTStreamFormat
@end

@interface UYTDownloadPipeline : NSObject
+ (void)fetchFormatsForVideoID:(NSString *)videoID
                    completion:(void (^)(NSArray<UYTStreamFormat *> *formats, NSError *error))completion;
+ (UYTStreamFormat *)streamFormatFromDict:(NSDictionary *)f url:(NSString *)url;
+ (UYTStreamFormat *)bestMuxedFormat:(NSArray<UYTStreamFormat *> *)formats;
+ (UYTStreamFormat *)bestAudioFormat:(NSArray<UYTStreamFormat *> *)formats;
@end

@implementation UYTDownloadPipeline

+ (NSDictionary *)clientContext {
    return @{@"context": @{@"client": @{
        @"clientName": @"IOS",
        @"clientVersion": UYTClientVersion,
        @"deviceMake": @"Apple",
        @"deviceModel": @"iPhone16,2",
        @"osName": @"iOS",
        @"osVersion": @"18.5.0.22F76",
        @"hl": @"en",
        @"timeZone": @"UTC",
        @"utcOffsetMinutes": @0
    }},
    @"contentCheckOk": @YES,
    @"racyCheckOk": @YES};
}

+ (void)fetchFormatsForVideoID:(NSString *)videoID
                    completion:(void (^)(NSArray<UYTStreamFormat *> *, NSError *))completion {
    NSMutableDictionary *body = [[self clientContext] mutableCopy];
    body[@"videoId"] = videoID;
    body[@"playbackContext"] = @{@"contentPlaybackContext": @{@"html5Preference": @"HTML5_PREF_WANTS"}};

    NSURL *url = [NSURL URLWithString:UYTInnertubeURL];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"com.google.ios.youtube/19.45.1 (iPhone16,2; U; CPU iOS 18_5_0 like Mac OS X;)" forHTTPHeaderField:@"User-Agent"];
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (err || !data) {
                completion(@[], err ?: [NSError errorWithDomain:@"UYTDownload" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"empty response"}]);
                return;
            }
            NSError *jsonErr = nil;
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonErr];
            if (!json) {
                completion(@[], jsonErr);
                return;
            }
            NSArray *streams = json[@"streamingData"][@"adaptiveFormats"];
            NSArray *muxed = json[@"streamingData"][@"formats"];
            NSMutableArray<UYTStreamFormat *> *out = [NSMutableArray array];
            NSMutableArray<NSDictionary *> *ciphered = [NSMutableArray array];
            for (NSArray *list in @[streams ?: @[], muxed ?: @[]]) {
                for (NSDictionary *f in list) {
                    NSString *u = f[@"url"];
                    if (u) {
                        [out addObject:[self streamFormatFromDict:f url:u]];
                        continue;
                    }
                    // No plain url: YouTube gated this format behind a
                    // signatureCipher. Resolve those as a batch below instead
                    // of dropping them (was: `continue` - silently discarded
                    // every format whenever ALL of them were ciphered, which
                    // left `out` empty and produced NSURLErrorUnsupportedURL
                    // (-1002) downstream once uYou's own broken native
                    // extraction was the only thing left to fall back to).
                    NSString *cipher = f[@"signatureCipher"] ?: f[@"cipher"];
                    if (cipher) [ciphered addObject:f];
                }
            }

            if (ciphered.count == 0) {
                completion(out, nil);
                return;
            }

            [UYTSigDecipher playerContextForVideoID:videoID completion:^(UYTPlayerJSContext *player, NSError *sigErr) {
                if (!player) {
                    UYTLog(@"[UYTPipeline] signature decipher unavailable for %@ (%@); %lu ciphered format(s) dropped",
                          videoID, sigErr.localizedDescription, (unsigned long)ciphered.count);
                    completion(out, nil);
                    return;
                }
                NSUInteger deciphered = 0;
                for (NSDictionary *f in ciphered) {
                    NSString *cipher = f[@"signatureCipher"] ?: f[@"cipher"];
                    NSString *resolved = [UYTSigDecipher resolveURLFromSignatureCipher:cipher usingPlayer:player];
                    if (resolved) {
                        [out addObject:[self streamFormatFromDict:f url:resolved]];
                        deciphered++;
                    }
                }
                UYTLog(@"[UYTPipeline] deciphered %lu/%lu ciphered format(s) for %@",
                      (unsigned long)deciphered, (unsigned long)ciphered.count, videoID);
                completion(out, nil);
            }];
        }];
    [task resume];
}

+ (UYTStreamFormat *)streamFormatFromDict:(NSDictionary *)f url:(NSString *)url {
    UYTStreamFormat *sf = [[UYTStreamFormat alloc] init];
    sf.url = url;
    sf.itag = [f[@"itag"] integerValue];
    sf.mimeType = f[@"mimeType"];
    sf.bitrate = [f[@"bitrate"] longLongValue];
    sf.qualityLabel = f[@"qualityLabel"];
    sf.hasVideo = [sf.mimeType hasPrefix:@"video"];
    sf.hasAudio = [sf.mimeType hasPrefix:@"audio"] || ([sf.mimeType hasPrefix:@"video"] && ![f objectForKey:@"qualityLabel"]);
    return sf;
}

+ (UYTStreamFormat *)bestMuxedFormat:(NSArray<UYTStreamFormat *> *)formats {
    UYTStreamFormat *best = nil;
    for (UYTStreamFormat *f in formats)
        if (f.hasVideo && f.hasAudio && (!best || f.bitrate > best.bitrate)) best = f;
    return best;
}

+ (UYTStreamFormat *)bestAudioFormat:(NSArray<UYTStreamFormat *> *)formats {
    UYTStreamFormat *best = nil;
    for (UYTStreamFormat *f in formats)
        if (f.hasAudio && !f.hasVideo && [f.mimeType containsString:@"mp4"]
            && (!best || f.bitrate > best.bitrate)) best = f;
    return best;
}

@end

// --- innertube URLs, per leg ------------------------------------------------

// "<vid>" -> muxed URL, "<vid>|audio" -> audio-only URL. uYou makes an audio
// and a video DownloadItem per download; before, both got the muxed URL, so
// the audio leg's file was really the whole video.
static NSMutableDictionary<NSString *, NSString *> *UYTResolvedURLs;

static void UYTStoreResolvedURL(NSString *key, NSString *url) {
    if (!key.length || !url.length) return;
    @synchronized ([UYTStreamFormat class]) {
        if (!UYTResolvedURLs) UYTResolvedURLs = [NSMutableDictionary dictionary];
        UYTResolvedURLs[key] = url;
    }
}

static NSString *UYTGetResolvedURL(NSString *key) {
    @synchronized ([UYTStreamFormat class]) { return UYTResolvedURLs[key]; }
}

#pragma mark - Finalization monitor and fallback

// Last resort when uYou's own merge/finalize didn't finish: produce the file
// with our FFmpeg helpers and write the same DB row uYou would.
static void UYTManualFinalize(id uyouItem, NSString *why) {
    NSString *vid = UYTGet(uyouItem, @"videoID");
    NSString *filePath = UYTGet(uyouItem, @"filePath");
    int type = [UYTGet(uyouItem, @"type") intValue];
    UYTLog(@"[UYTPipeline] manual finalize %@ (%@)", UYTGet(uyouItem, @"downloadIdentifier"), why);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *tmpMP4 = UYTGet(uyouItem, @"tmpMP4Path");
        NSString *tmpVideo = UYTGet(uyouItem, @"tmpVideoPath");
        NSString *tmpAudio = UYTGet(uyouItem, @"tmpAudioPath");
        [fm createDirectoryAtPath:filePath.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        BOOL ok = [fm fileExistsAtPath:filePath];
        if (!ok && type != 0 && [fm fileExistsAtPath:tmpMP4]) ok = [fm moveItemAtPath:tmpMP4 toPath:filePath error:nil];
        if (!ok && type != 0 && [fm fileExistsAtPath:tmpVideo] && [fm fileExistsAtPath:tmpAudio])
            ok = UYTFFMergeToMP4(tmpVideo, tmpAudio, filePath);
        if (!ok && type == 0 && [fm fileExistsAtPath:tmpAudio])
            ok = UYTFFAudioToM4A(tmpAudio, filePath) || [fm copyItemAtPath:tmpAudio toPath:filePath error:nil];
        if (!ok) { UYTLog(@"[UYTPipeline] manual finalize could not produce %@", filePath); return; }

        unsigned long long size = [[fm attributesOfItemAtPath:filePath error:nil] fileSize];
        NSTimeInterval duration = CMTimeGetSeconds([AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:filePath] options:nil].duration);
        if (isnan(duration) || isinf(duration)) duration = 0;
        UYTDownloadsDBInsertCompleted(UYTGet(uyouItem, @"downloadIdentifier") ?: vid, vid ?: @"",
                                      UYTGet(uyouItem, @"title"), UYTGet(uyouItem, @"channel"), UYTGet(uyouItem, @"channelURL"),
                                      UYTGet(uyouItem, @"qualityLabel"), UYTGet(uyouItem, @"typeAndQuality"),
                                      size, duration, [NSString stringWithFormat:@"%d", type],
                                      UYTGet(uyouItem, @"path") ?: filePath.lastPathComponent);
        dispatch_async(dispatch_get_main_queue(), ^{
            UYTSaveThumbnail(uyouItem, vid);
            UYTSet(uyouItem, @"isFinished", @YES);
            @try { [[%c(DownloadsManager) sharedInstance] deleteUYouItem:uyouItem]; } @catch (NSException *e) {}
            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            [nc postNotificationName:@"com.miro.uyou_reloadDownloadedVC" object:nil];
            [nc postNotificationName:@"reloadDownloadingVCNotification" object:nil];
        });
    });
}

extern "C" void UYTManualFinalizeItem(id uyouItem, NSString *why) {
    if (uyouItem) UYTManualFinalize(uyouItem, why);
}

// Watches one uYouItem after its merge/metadata step was handed to uYou.
// Logs the outcome (so a "plays nothing" report has evidence) and falls back
// to UYTManualFinalize if uYou reports an error or stops making progress.
extern "C" void UYTMonitorFinalize(id uyouItem) {
    if (!uyouItem) return;
    static char kMonitored;
    if (objc_getAssociatedObject(uyouItem, &kMonitored)) return;
    objc_setAssociatedObject(uyouItem, &kMonitored, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSDate *start = [NSDate date];
    __block NSDate *lastChange = [NSDate date];
    __block NSString *lastState = nil;
    // The tick block is parked on the item to keep it alive between ticks;
    // stop() swaps it out again so item <-> block don't keep each other alive.
    void (^stop)(void) = ^{ objc_setAssociatedObject(uyouItem, &kMonitored, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC); };
    __block void (^tick)(void);
    __block __weak void (^weakTick)(void);
    weakTick = tick = ^{
        NSString *filePath = UYTGet(uyouItem, @"filePath");
        NSString *info = UYTGet(uyouItem, @"conversionInfoText") ?: @"";
        BOOL finished = [UYTGet(uyouItem, @"isFinished") boolValue];
        BOOL exists = filePath.length && [[NSFileManager defaultManager] fileExistsAtPath:filePath];
        NSString *state = [NSString stringWithFormat:@"%@|%@|%d|%d", info, UYTGet(uyouItem, @"conversionPercentage"), finished, exists];
        if (![state isEqualToString:lastState]) { lastState = state; lastChange = [NSDate date]; }
        void (^again)(void) = weakTick;

        // downloadedLocation (read by uYou after merging, from the binary):
        // 0 = keep in uYou, 2 = uYou + Photos, anything else = Photos only,
        // where uYou deletes its copy after exporting - not a failure.
        BOOL photosOnly = ([[NSUserDefaults standardUserDefaults] integerForKey:@"downloadedLocation"] & ~2) != 0;
        if (finished && (exists || photosOnly)) {
            NSString *vid = UYTGet(uyouItem, @"videoID");
            UYTLog(@"[UYTPipeline] finalized %@ in %.0fs: %@ size=%@ playable=%d", UYTGet(uyouItem, @"downloadIdentifier"),
                   -[start timeIntervalSinceNow], filePath.lastPathComponent,
                   [[NSFileManager defaultManager] attributesOfItemAtPath:filePath error:nil][NSFileSize],
                   UYTAssetIsPlayable(filePath, [UYTGet(uyouItem, @"type") intValue] != 0));
            UYTSaveThumbnail(uyouItem, vid);
            stop();
            return;
        }
        if ([info hasPrefix:@"Error"]) { stop(); UYTManualFinalize(uyouItem, info); return; }
        if (-[lastChange timeIntervalSinceNow] > 120 || -[start timeIntervalSinceNow] > 1800) {
            stop();
            UYTManualFinalize(uyouItem, [NSString stringWithFormat:@"no progress for %.0fs (state %@)", -[lastChange timeIntervalSinceNow], state]);
            return;
        }
        if (again) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), again);
    };
    objc_setAssociatedObject(uyouItem, &kMonitored, tick, OBJC_ASSOCIATION_COPY_NONATOMIC); // keeps the block alive
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), tick);
}

#pragma mark - SABR jobs (one per uYouItem)

@interface UYTSABRJob : NSObject
@property (nonatomic, strong) id uyouItem;
@property (nonatomic, strong) id audioLeg;
@property (nonatomic, strong) id videoLeg;
@property (nonatomic, copy) NSString *videoID;
@property (nonatomic, assign) BOOL audioOnly;
@property (nonatomic, assign) BOOL started;
@property (nonatomic, strong) NSDate *startDate;
@end
@implementation UYTSABRJob @end

// Strong refs until the job ends: before, the completion only held the
// DownloadItem weakly and silently dropped finished downloads whenever uYou
// released it ("deallocated before SABR finished").
static NSMutableDictionary<NSString *, UYTSABRJob *> *gSABRJobs; // main thread only

static NSArray *UYTJobLegs(UYTSABRJob *job) {
    NSMutableArray *legs = [NSMutableArray array];
    if (job.audioLeg) [legs addObject:job.audioLeg];
    if (job.videoLeg) [legs addObject:job.videoLeg];
    return legs;
}

static void UYTJobProgress(UYTSABRJob *job, double frac, unsigned long long bytes) {
    static NSByteCountFormatter *fmt;
    if (!fmt) { fmt = [NSByteCountFormatter new]; fmt.countStyle = NSByteCountFormatterCountStyleFile; }
    // SABR has no upfront Content-Length: estimate the total from bytes/fraction.
    NSTimeInterval elapsed = -[job.startDate timeIntervalSinceNow];
    NSString *done = [fmt stringFromByteCount:(long long)bytes];
    NSString *total = frac > 0.02 ? [fmt stringFromByteCount:(long long)(bytes / frac)] : nil;
    double bps = elapsed > 0.5 ? bytes / elapsed : 0;
    NSString *speed = bps > 0 ? [NSString stringWithFormat:@"%@/s", [fmt stringFromByteCount:(long long)bps]] : nil;
    int remaining = (frac > 0.02 && elapsed > 0.5) ? (int)(elapsed / frac * (1.0 - frac)) : 0;
    for (id leg in UYTJobLegs(job)) {
        UYTSet(leg, @"progress", @((float)frac));
        UYTSet(leg, @"downloadedSize", done);
        if (total) UYTSet(leg, @"totalSize", total);
        if (speed) UYTSet(leg, @"speed", speed);
        UYTSet(leg, @"remainingTime", @(remaining));
        UYTPostProgress(leg);
    }
}

static BOOL UYTPlaceFile(NSString *src, NSString *dst) {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dst.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    [fm removeItemAtPath:dst error:nil];
    NSError *err = nil;
    if ([fm moveItemAtPath:src toPath:dst error:&err]) return YES;
    if ([fm copyItemAtPath:src toPath:dst error:&err]) { [fm removeItemAtPath:src error:nil]; return YES; }
    UYTLog(@"[UYTPipeline] could not place %@ at %@: %@", src.lastPathComponent, dst, err);
    return NO;
}

static void UYTJobFinish(UYTSABRJob *job, NSString *videoPath, NSString *audioPath, NSString *error) {
    NSString *ident = UYTGet(job.uyouItem, @"downloadIdentifier");
    void (^end)(void) = ^{ if (ident) [gSABRJobs removeObjectForKey:ident]; };
    if (error) {
        for (id leg in UYTJobLegs(job)) UYTFailLeg(leg, error);
        end();
        return;
    }
    id ui = job.uyouItem;
    // Our tracks are always H.264 + AAC. Make uYou agree before it derives its
    // temp names: isMP4 becomes YES (its MP4 merge, not the MKV + libx264
    // re-encode path) and the temp files get honest .mp4/.m4a extensions -
    // a fake .webm name holding MP4 data is what AVFoundation chokes on.
    // Setting audioFormat (not tmpAudioPath, which has no setter: #1010) is
    // how uYou itself picks the name.
    UYTLog(@"[UYTPipeline] %@ formats before: video=%@ audio=%@ isMP4=%@", ident,
           UYTGet(ui, @"videoFormat"), UYTGet(ui, @"audioFormat"), UYTGet(ui, @"isMP4"));
    if (!job.audioOnly) UYTSet(ui, @"videoFormat", @"mp4");
    UYTSet(ui, @"audioFormat", @"m4a");
    NSString *tmpVideo = job.audioOnly ? nil : UYTGet(ui, @"tmpVideoPath");
    NSString *tmpAudio = UYTGet(ui, @"tmpAudioPath");
    UYTLog(@"[UYTPipeline] %@ temp targets: video=%@ audio=%@ final=%@", ident, tmpVideo, tmpAudio, UYTGet(ui, @"filePath"));

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = YES;
        if (tmpVideo) {
            // Fragmented MP4 straight from SABR; uYou's ffmpeg merge (-c copy)
            // writes a regular MP4 from it.
            ok = UYTProbeContainer(videoPath) == UYTContainerMP4 && UYTPlaceFile(videoPath, tmpVideo);
        }
        if (ok) {
            // AAC in fragmented MP4: AVFoundation (audio-only metadata step)
            // and ffmpeg (merge) both read it as is. No ffmpeg pass here on
            // purpose - uYou's MobileFFmpeg (FFmpeg 4.2) can't run two jobs
            // at once, and uYou starts its own merge right after this.
            ok = UYTProbeContainer(audioPath) == UYTContainerMP4 && UYTPlaceFile(audioPath, tmpAudio);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!ok) {
                for (id leg in UYTJobLegs(job)) UYTFailLeg(leg, @"Could not save the downloaded tracks");
                end();
                return;
            }
            // Mirror createDownloadTask's completion block for each leg.
            for (id leg in UYTJobLegs(job)) {
                BOOL isAudioLeg = (leg == job.audioLeg);
                UYTSet(leg, @"filePath", isAudioLeg ? tmpAudio : tmpVideo);
                UYTSet(leg, @"progress", @1.0f);
                UYTSet(leg, @"remainingTime", @0);
                UYTSet(leg, @"status", @2);
                UYTPostProgress(leg);
            }
            BOOL finished = NO;
            @try { finished = [[ui valueForKey:@"isDownloadFinished"] boolValue]; } @catch (NSException *e) {}
            UYTLog(@"[UYTPipeline] %@ tracks placed in %.0fs; isDownloadFinished=%d isMP4=%@ - handing to uYou",
                   ident, -[job.startDate timeIntervalSinceNow], finished, UYTGet(ui, @"isMP4"));
            DownloadsManager *mgr = [%c(DownloadsManager) sharedInstance];
            if (finished) {
                @try {
                    if (job.audioOnly) [mgr addMetadataToAudioForDownloadItem:job.audioLeg];
                    else [mgr mergeAudioWithVideoForDownloadItem:(job.videoLeg ?: job.audioLeg)];
                } @catch (NSException *e) {
                    UYTLog(@"[UYTPipeline] uYou finalize threw %@ - finishing manually", e);
                    UYTManualFinalize(ui, e.reason);
                }
                UYTMonitorFinalize(ui);
            } else {
                UYTManualFinalize(ui, @"isDownloadFinished=NO after placing tracks");
            }
            for (id leg in UYTJobLegs(job))
                [[NSNotificationCenter defaultCenter] postNotificationName:@"downloadDidCompleteNotification" object:leg];
            end();
        });
    });
}

// Called for each leg uYou starts that has no working URL.
static void UYTSABRAttachLeg(id leg) {
    id ui = UYTGet(leg, @"uYouItem");
    NSString *ident = UYTGet(ui, @"downloadIdentifier");
    NSString *vid = UYTGet(ui, @"videoID") ?: UYTGet(leg, @"videoID");
    if (!ui || !ident.length || !vid.length) { UYTFailLeg(leg, @"Download item is missing its uYou metadata"); return; }
    objc_setAssociatedObject(leg, &kUYTSABRDrivenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    if (!gSABRJobs) gSABRJobs = [NSMutableDictionary dictionary];
    UYTSABRJob *job = gSABRJobs[ident];
    if (!job) {
        job = [UYTSABRJob new];
        job.uyouItem = ui;
        job.videoID = vid;
        job.audioOnly = ([UYTGet(ui, @"type") intValue] == 0);
        gSABRJobs[ident] = job;
    }
    NSString *legID = [UYTGet(leg, @"downloadIdentifier") description] ?: @"";
    if ([legID hasSuffix:@"_Video"]) job.videoLeg = leg; else job.audioLeg = leg;
    UYTLog(@"[UYTPipeline] SABR leg %@ attached (audioOnly=%d, type=%@, final=%@)", legID, job.audioOnly,
           UYTGet(ui, @"type"), UYTGet(ui, @"filePath"));
    if (job.started) return;
    job.started = YES;
    job.startDate = [NSDate date];
    UYTSABRDownloadTracks(vid, job.audioOnly, ^(double frac, unsigned long long bytes) {
        UYTJobProgress(job, frac, bytes);
    }, ^(NSString *videoPath, NSString *audioPath, NSString *error) {
        UYTJobFinish(job, videoPath, audioPath, error);
    });
}

#pragma mark - Hooks

%hook DownloadsManager
- (void)getLinksLocallyPlayerItem:(id)item videoID:(id)videoID sourceView:(id)sourceView isShorts:(BOOL)isShorts {
    NSString *vid = [NSString stringWithFormat:@"%@", videoID];
    // Pre-fetch plain stream URLs via innertube before uYou builds its items.
    // On YouTube 21.29+ this returns nothing and SABR takes over per leg.
    [UYTDownloadPipeline fetchFormatsForVideoID:vid completion:^(NSArray<UYTStreamFormat *> *formats, NSError *error) {
        if (error || formats.count == 0) {
            UYTLog(@"[UYTPipeline] no innertube formats for %@ (%@) - SABR will be used", vid, error.localizedDescription);
            return;
        }
        UYTStreamFormat *muxed = [UYTDownloadPipeline bestMuxedFormat:formats];
        UYTStreamFormat *audio = [UYTDownloadPipeline bestAudioFormat:formats];
        if (muxed.url.length) UYTStoreResolvedURL(vid, muxed.url);
        if (audio.url.length) UYTStoreResolvedURL([vid stringByAppendingString:@"|audio"], audio.url);
        UYTLog(@"[UYTPipeline] innertube URLs for %@: muxed itag=%ld audio itag=%ld", vid, (long)muxed.itag, (long)audio.itag);
    }];
    // Give the async fetch a moment before uYou creates its DownloadItems.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        %orig;
    });
}
%end

%hook DownloadItem
- (void)setRemoteURL:(NSURL *)url {
    NSString *vid = self.videoID ?: @"";
    NSString *legID = [UYTGet(self, @"downloadIdentifier") description] ?: @"";
    BOOL isAudioLeg = [legID hasSuffix:@"_Audio"];

    // 1. innertube URL for this leg (audio leg gets the audio stream).
    NSString *working = isAudioLeg ? (UYTGetResolvedURL([vid stringByAppendingString:@"|audio"]) ?: UYTGetResolvedURL(vid))
                                   : UYTGetResolvedURL(vid);
    NSURL *fixed = working.length ? [NSURL URLWithString:working] : nil;
    if (fixed) {
        UYTLog(@"[UYTPipeline] %@ -> innertube URL", legID);
        %orig(fixed);
        return;
    }

    // 2. SABR. Never fall through to uYou's own URL: on modern YouTube it is
    // unusable and fails instantly with -1002 (confirmed on-device).
    if (UYTSABRHasValidCaptureForVideoID(vid)) {
        UYTSABRAttachLeg(self);
        return;
    }
    UYTFailLeg(self, UYTSABRHasAnyCapture()
        ? @"Play this video for a few seconds first, then download it again."
        : @"Play the video for a few seconds before downloading.");
}

// uYou calls this right after setRemoteURL:. With no remoteURL (SABR-driven
// or failed above) uYou's task would fail instantly with -1002 and overwrite
// our status, so skip it.
- (void)createDownloadTask {
    id remote = UYTGet(self, @"remoteURL");
    if (!remote || objc_getAssociatedObject(self, &kUYTSABRDrivenKey)) {
        UYTLog(@"[UYTPipeline] skipping uYou's createDownloadTask for %@ (no URL / SABR-driven)", UYTGet(self, @"downloadIdentifier"));
        return;
    }
    %orig;
}

// Same for uYou's resume-on-foreground path.
- (void)resumeDownloadTask {
    id remote = UYTGet(self, @"remoteURL");
    if (!remote || objc_getAssociatedObject(self, &kUYTSABRDrivenKey)) return;
    %orig;
}
%end

// uYou drives the Downloading row's bar from its own NSURLSession task, which
// SABR downloads don't have; push the item's progress into the bar ourselves.
%hook DownloadingCell
- (void)updateProgressForInfoButton:(id)button downloadItem:(id)downloadItem {
    %orig;
    if (!downloadItem || !objc_getAssociatedObject(downloadItem, &kUYTSABRDrivenKey)) return;
    @try {
        float p = [[downloadItem valueForKey:@"progress"] floatValue];
        UIProgressView *bar = [button valueForKey:@"progressBar"];
        if ([bar isKindOfClass:[UIProgressView class]]) [bar setProgress:p animated:YES];
    } @catch (NSException *e) {}
}
%end

// uYou's video player returns silently when the file is missing - the
// "tapping the icon does nothing" report. Log what it was asked to open and
// say so on screen instead of doing nothing.
%hook PlayerManager
- (void)playVideoAtPath:(NSString *)path forVC:(id)vc {
    BOOL exists = path.length && [[NSFileManager defaultManager] fileExistsAtPath:path];
    UYTLog(@"[UYTPipeline] playVideoAtPath %@ exists=%d playable=%d", path, exists, exists && UYTAssetIsPlayable(path, YES));
    if (!exists) {
        @try { [[%c(DownloadsManager) sharedInstance] showHUDMessageWithText:@"File not found - download it again"]; } @catch (NSException *e) {}
    }
    %orig;
}
%end

// Belt-and-braces for the thumbnail crash: a nil image throws
// NSInvalidArgumentException and takes the app down; use a blank image.
%hook MPMediaItemArtwork
- (id)initWithImage:(UIImage *)image {
    if (!image) {
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(1, 1)];
        image = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {}];
    }
    return %orig(image);
}
%end

%ctor {
    %init;
}
