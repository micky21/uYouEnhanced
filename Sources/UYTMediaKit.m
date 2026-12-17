#import "UYTMediaKit.h"
#import "UYTLog.h"
#import <AVFoundation/AVFoundation.h>
#import <objc/message.h>

UYTContainer UYTProbeContainer(NSString *path) {
    if (!path.length) return UYTContainerUnknown;
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return UYTContainerUnknown;
    NSData *head = nil;
    @try { head = [fh readDataOfLength:12]; } @catch (NSException *e) {}
    [fh closeFile];
    if (head.length < 8) return UYTContainerUnknown;
    const uint8_t *b = head.bytes;
    if (b[0] == 0x1A && b[1] == 0x45 && b[2] == 0xDF && b[3] == 0xA3) return UYTContainerWebM;
    if (memcmp(b, "OggS", 4) == 0) return UYTContainerOgg;
    if (memcmp(b + 4, "ftyp", 4) == 0 || memcmp(b + 4, "moof", 4) == 0 ||
        memcmp(b + 4, "styp", 4) == 0 || memcmp(b + 4, "sidx", 4) == 0 ||
        memcmp(b + 4, "moov", 4) == 0) return UYTContainerMP4;
    return UYTContainerUnknown;
}

BOOL UYTFileLooksLikeWebm(NSString *path) {
    switch (UYTProbeContainer(path)) {
        case UYTContainerWebM: case UYTContainerOgg: return YES;
        case UYTContainerMP4: return NO;
        default: return [path.pathExtension.lowercaseString isEqualToString:@"webm"];
    }
}

BOOL UYTFFAvailable(void) {
    Class c = NSClassFromString(@"MobileFFmpeg");
    return c && [c respondsToSelector:@selector(executeWithArguments:)];
}

static BOOL UYTUYouFFmpegBusy(void) {
    @try {
        Class dm = NSClassFromString(@"DownloadsManager");
        id mgr = [dm respondsToSelector:@selector(sharedInstance)] ? [dm performSelector:@selector(sharedInstance)] : nil;
        id running = [mgr valueForKey:@"ffmpegExecutions"];
        return [running respondsToSelector:@selector(count)] && [running count] > 0;
    } @catch (NSException *e) {
        return NO;
    }
}

int UYTFFRun(NSArray<NSString *> *arguments) {
    Class c = NSClassFromString(@"MobileFFmpeg");
    if (!c || ![c respondsToSelector:@selector(executeWithArguments:)]) {
        UYTLog(@"[UYTMedia] MobileFFmpeg not loaded - cannot run ffmpeg %@", [arguments componentsJoinedByString:@" "]);
        return -1;
    }
    static dispatch_queue_t q; static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("com.uyouenhanced.ffmpeg", DISPATCH_QUEUE_SERIAL); });
    __block int rc = -1;
    NSDate *start = [NSDate date];
    // MobileFFmpeg 4.2 (uYou's copy) keeps global state: never overlap with
    // a conversion uYou itself started (its DownloadsManager.ffmpegExecutions).
    for (int waited = 0; waited < 600 && UYTUYouFFmpegBusy(); waited++) {
        if (waited == 0) UYTLog(@"[UYTMedia] waiting for uYou's own ffmpeg job to finish");
        [NSThread sleepForTimeInterval:1.0];
    }
    dispatch_sync(q, ^{
        int (*exec)(id, SEL, NSArray *) = (int (*)(id, SEL, NSArray *))objc_msgSend;
        @try { rc = exec(c, @selector(executeWithArguments:), arguments); }
        @catch (NSException *e) { UYTLog(@"[UYTMedia] ffmpeg threw %@", e); rc = -2; }
    });
    UYTLog(@"[UYTMedia] ffmpeg rc=%d in %.1fs: %@", rc, -[start timeIntervalSinceNow], [arguments componentsJoinedByString:@" "]);
    return rc;
}

static BOOL UYTFileNonEmpty(NSString *path) {
    return [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil] fileSize] > 0;
}

static BOOL UYTRunTo(NSString *output, NSArray<NSString *> *args) {
    [[NSFileManager defaultManager] removeItemAtPath:output error:nil];
    int rc = UYTFFRun(args);
    if (rc == 0 && UYTFileNonEmpty(output)) return YES;
    [[NSFileManager defaultManager] removeItemAtPath:output error:nil];
    return NO;
}

BOOL UYTFFRemuxToMP4(NSString *input, NSString *output) {
    return UYTRunTo(output, @[@"-y", @"-loglevel", @"error", @"-i", input,
                              @"-map", @"0", @"-c", @"copy", @"-movflags", @"+faststart",
                              @"-f", @"mp4", output]);
}

BOOL UYTFFMergeToMP4(NSString *videoInput, NSString *audioInput, NSString *output) {
    return UYTRunTo(output, @[@"-y", @"-loglevel", @"error", @"-i", videoInput, @"-i", audioInput,
                              @"-map", @"0:v:0", @"-map", @"1:a:0", @"-c", @"copy",
                              @"-movflags", @"+faststart", @"-f", @"mp4", output]);
}

BOOL UYTFFAudioToM4A(NSString *input, NSString *output) {
    NSArray *copy = @[@"-y", @"-loglevel", @"error", @"-i", input, @"-vn",
                      @"-c:a", @"copy", @"-movflags", @"+faststart", @"-f", @"ipod", output];
    if (UYTRunTo(output, copy) && UYTAssetIsPlayable(output, NO)) return YES;
    // Not AAC (Opus/Vorbis from WebM): transcode. aac_at = Apple's encoder.
    for (NSString *enc in @[@"aac_at", @"aac"]) {
        NSArray *tx = @[@"-y", @"-loglevel", @"error", @"-i", input, @"-vn",
                        @"-c:a", enc, @"-b:a", @"160k", @"-movflags", @"+faststart", @"-f", @"ipod", output];
        if (UYTRunTo(output, tx) && UYTAssetIsPlayable(output, NO)) return YES;
    }
    return NO;
}

BOOL UYTFFTranscodeToH264MP4(NSString *input, NSString *output) {
    NSArray *hw = @[@"-y", @"-loglevel", @"error", @"-i", input, @"-map", @"0:v:0", @"-map", @"0:a:0?",
                    @"-c:v", @"h264_videotoolbox", @"-b:v", @"6M", @"-c:a", @"aac", @"-b:a", @"160k",
                    @"-movflags", @"+faststart", @"-f", @"mp4", output];
    if (UYTRunTo(output, hw) && UYTAssetIsPlayable(output, YES)) return YES;
    NSArray *sw = @[@"-y", @"-loglevel", @"error", @"-i", input, @"-map", @"0:v:0", @"-map", @"0:a:0?",
                    @"-c:v", @"libx264", @"-preset", @"ultrafast", @"-crf", @"23", @"-c:a", @"aac", @"-b:a", @"160k",
                    @"-movflags", @"+faststart", @"-f", @"mp4", output];
    return UYTRunTo(output, sw) && UYTAssetIsPlayable(output, YES);
}

BOOL UYTAssetIsPlayable(NSString *path, BOOL needVideo) {
    if (!path.length || !UYTFileNonEmpty(path)) return NO;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
    BOOL hasAudio = [asset tracksWithMediaType:AVMediaTypeAudio].count > 0;
    BOOL hasVideo = [asset tracksWithMediaType:AVMediaTypeVideo].count > 0;
    BOOL ok = asset.playable && (needVideo ? hasVideo : hasAudio) && CMTimeGetSeconds(asset.duration) > 0;
    if (!ok) UYTLog(@"[UYTMedia] not playable: %@ (playable=%d audio=%d video=%d dur=%.1f)", path.lastPathComponent,
                    asset.playable, hasAudio, hasVideo, CMTimeGetSeconds(asset.duration));
    return ok;
}
