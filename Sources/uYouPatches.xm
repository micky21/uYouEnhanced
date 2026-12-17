#import "uYouPlus.h"
#import "uYouPatches.h"
#import <AVFoundation/AVFoundation.h>
#import "UYTMediaKit.h"
#import "UYTLog.h"

# pragma mark - uYou Patches
// Uses reverse-engineered uYou 3.0.4 source for reference.
//
// Comprehensive download system rework addressing:
//   #948  - Downloads fail on latest YouTube versions
//   #795  - Speed overlay + auto-fullscreen + audio download broken
//   #681  - Speed controls stop working after some time
//   #520  - Downloads stuck at 100% (signing entitlements)
//   #241  - Downloads can't play or save to camera roll
//   #70   - Downloads take half video length, break on app close
//   #57   - Swipe down to exit fullscreen broken when related videos disabled
//   #771  - Downloads stuck at conversion (webm audio format since v19.22)
//   #465  - Downloads stuck at 100% (same root cause as #771)

// Shared access group / sideloading utilities
static NSString *uYouAccessGroupIDInternal() {
    NSDictionary *query = [NSDictionary dictionaryWithObjectsAndKeys:
                           (__bridge NSString *)kSecClassGenericPassword, (__bridge NSString *)kSecClass,
                           @"bundleSeedID", kSecAttrAccount,
                           @"", kSecAttrService,
                           (id)kCFBooleanTrue, kSecReturnAttributes,
                           nil];
    CFDictionaryRef result = nil;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
    if (status == errSecItemNotFound) {
        status = SecItemAdd((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
        if (status != errSecSuccess) {
            return nil;
        }
    }
    NSString *accessGroup = [(__bridge NSDictionary *)result objectForKey:(__bridge NSString *)kSecAttrAccessGroup];
    if (accessGroup) {
        NSArray *components = [accessGroup componentsSeparatedByString:@"."];
        if (components.count >= 2) {
            return components[0];
        }
    }
    return accessGroup;
}

static BOOL uYouIsSideStoreInternal() {
    NSString *accessGroup = uYouAccessGroupIDInternal();
    if (accessGroup && ![accessGroup isEqualToString:@""]) {
        NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
        NSString *embeddedProfile = [bundlePath stringByAppendingPathComponent:@"embedded.mobileprovision"];
        if ([[NSFileManager defaultManager] fileExistsAtPath:embeddedProfile]) {
            NSData *profileData = [NSData dataWithContentsOfFile:embeddedProfile];
            if (profileData) {
                NSString *profileString = [[NSString alloc] initWithData:profileData encoding:NSASCIIStringEncoding];
                if ([profileString containsString:@"SideStore"] || [profileString containsString:@"sidestore"]) {
                    return YES;
                }
            }
        }
    }
    return NO;
}

NSString *uYouAccessGroupID() {
    return uYouAccessGroupIDInternal();
}

BOOL uYouIsSideStore() {
    return uYouIsSideStoreInternal();
}

// ============================================================================
// MARK: - Core uYou Fixes
// ============================================================================

%group gYouFixes

// Workaround for qnblackcat/uYouPlus#10 - Prevent crash on nil traitCollection
%hook UIViewController
- (UITraitCollection *)traitCollection {
    @try {
        return %orig;
    } @catch(NSException *e) {
        return [UITraitCollection currentTraitCollection];
    }
}
%end

// Prevent uYou player bar from showing when not playing downloaded media
%hook PlayerManager
- (void)pause {
    if (isnan([self progress]))
        return;
    %orig;
}
%end

// Fix stretched artwork in uYou's player view - https://github.com/MiRO92/uYou-for-YouTube/issues/287
%hook ArtworkImageView
- (id)imageView {
    UIImageView *imageView = %orig;
    imageView.contentMode = UIViewContentModeScaleAspectFit;
    // Make artwork a bit bigger
    UIView *artworkImageView = imageView.superview;
    if (artworkImageView != nil && !artworkImageView.translatesAutoresizingMaskIntoConstraints) {
        [artworkImageView.leftAnchor constraintEqualToAnchor:artworkImageView.superview.leftAnchor constant:16].active = YES;
        [artworkImageView.rightAnchor constraintEqualToAnchor:artworkImageView.superview.rightAnchor constant:-16].active = YES;
    }
    return imageView;
}
%end

// Fix navigation bar showing a lighter grey with default dark mode
// https://github.com/therealFoxster/uYouPlus/commit/8db8197
%hook YTCommonColorPalette
- (UIColor *)brandBackgroundSolid {
    BOOL darkPageStyle = NO;
    if ([self respondsToSelector:@selector(pageStyle)]) {
        darkPageStyle = (self.pageStyle == 1);
    } else {
        darkPageStyle = (UITraitCollection.currentTraitCollection.userInterfaceStyle == UIUserInterfaceStyleDark);
    }
    return darkPageStyle ? [UIColor colorWithRed:0.05882352941176471 green:0.05882352941176471 blue:0.05882352941176471 alpha:1.0] : %orig;
}
%end

// Fix uYou's appearance not updating if the app is backgrounded
static DownloadsPagerVC *downloadsPagerVC;
static NSUInteger selectedTabIndex;
%hook DownloadsPagerVC
- (id)init {
    downloadsPagerVC = %orig;
    return downloadsPagerVC;
}
- (void)viewPager:(id)viewPager didChangeTabToIndex:(NSUInteger)arg1 fromTabIndex:(NSUInteger)arg2 {
    %orig; selectedTabIndex = arg1;
}
%end
static void refreshUYouAppearance() {
    if (!downloadsPagerVC) return;
    @try {
    [downloadsPagerVC updatePageStyles];
    for (UIViewController *vc in [downloadsPagerVC viewControllers]) {
        if ([vc isKindOfClass:%c(DownloadingVC)]) {
            [(DownloadingVC *)vc updatePageStyles];
            for (UITableViewCell *cell in [(DownloadingVC *)vc tableView].visibleCells)
                if ([cell isKindOfClass:%c(DownloadingCell)])
                    [(DownloadingCell *)cell updatePageStyles];
        }
        else if ([vc isKindOfClass:%c(DownloadedVC)]) {
            [(DownloadedVC *)vc updatePageStyles];
            for (UITableViewCell *cell in [(DownloadedVC *)vc tableView].visibleCells)
                if ([cell isKindOfClass:%c(DownloadedCell)])
                    [(DownloadedCell *)cell updatePageStyles];
        }
    }
    for (UIView *subview in [downloadsPagerVC view].subviews) {
        if ([subview isKindOfClass:[UIScrollView class]]) {
            UIScrollView *tabs = (UIScrollView *)subview;
            NSUInteger i = 0;
            for (UIView *item in tabs.subviews) {
                if ([item isKindOfClass:[UILabel class]]) {
                    UILabel *tabLabel = (UILabel *)item;
                    if (i == selectedTabIndex) {} // Selected tab should be excluded
                    else [tabLabel setTextColor:[UILabel _defaultColor]];
                    i++;
                }
            }
        }
    }
    } @catch (NSException *e) {
        HBLogWarn(@"[uYouPatches] refreshUYouAppearance failed: %@", e);
    }
}
%hook UIViewController
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection {
    %orig;
    dispatch_async(dispatch_get_main_queue(), ^{ refreshUYouAppearance(); });
}
%end

// Prevent uYou's playback from colliding with YouTube's
%hook PlayerVC
- (void)close {
    %orig;
    [[%c(PlayerManager) sharedInstance] setSource:nil];
}
%end
%hook HAMPlayerInternal
- (void)play {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[%c(PlayerManager) sharedInstance] pause];
    });
    %orig;
}
%end

// Temporarily disable uYou's bouncy animation cause it's buggy
%hook SSBouncyButton
- (void)beginShrinkAnimation {}
- (void)beginEnlargeAnimation {}
%end

// Fix uYou download dialog image + label spacing
%hook GOODialogView
- (id)imageView {
    UIImageView *imageView = %orig;
    UILabel *dialogTitleLabel = nil;
    @try { dialogTitleLabel = [self valueForKey:@"titleLabel"]; } @catch (NSException *e) {}
    if ([dialogTitleLabel.text containsString:@"uYou\n"]) {
        // Load icon_clipped.png from uYouBundle.bundle
        NSString *bundlePath = [[NSBundle mainBundle] pathForResource:@"uYouBundle" ofType:@"bundle"];
        NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];
        NSString *iconPath = [bundle pathForResource:@"icon_clipped" ofType:@"png"];
        UIImage *icon = [UIImage imageWithContentsOfFile:iconPath];
        [imageView setImage:icon];
        // Resize image to 30x30
        CGSize size = CGSizeMake(30, 30);
        UIGraphicsBeginImageContextWithOptions(size, NO, 0.0);
        [icon drawInRect:CGRectMake(0, 0, size.width, size.height)];
        UIImage *resizedImage = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
        [imageView setImage:resizedImage];
    }
    return imageView;
}
// Increase space between uYou label and video title
- (id)titleLabel {
    UILabel *titleLabel = %orig;
    if ([titleLabel.text containsString:@"uYou\n"] &&
        ![titleLabel.text containsString:@"uYou\n\n"]
    ) {
        NSString *text = [titleLabel.text stringByReplacingOccurrencesOfString:@"uYou\n" withString:@"uYou\n\n"];
        [titleLabel setText:text];
    }
    return titleLabel;
}
%end

%end // gYouFixes

// Fix uYou varispeed controller fallback.
%group gVarispeedFallbackFix
%hook YTPlayerViewController
- (id)varispeedController {
    id controller = %orig;
    if (controller == nil && [self respondsToSelector:@selector(overlayManager)]) {
        @try {
            id overlayManager = [self overlayManager];
            if (overlayManager && [overlayManager respondsToSelector:@selector(varispeedController)])
                controller = [overlayManager varispeedController];
        } @catch (NSException *e) {
            HBLogWarn(@"[uYouPatches] varispeedController fallback failed: %@", e);
        }
    }
    return controller;
}
%end
%end // gVarispeedFallbackFix

// uYou Download Fixes (Comprehensive Rework)
// Addresses: #948, #70, #520, #241, #814, #813, #735
// Based on reverse-engineered uYou 3.0.4 source

%group gYouDownloadFixes

// --- Background Download Session Support (#70) ---
// uYou uses AFHTTPSessionManager with session identifier "com.miro.uyou".
// The session is NOT configured for background transfers, so downloads break
// when the app is backgrounded or killed. Fix: enable background session
// configuration so iOS can continue downloads in the background.

%hook DownloadsManager
- (void)setupURLSessionConfiguration {
    // Background-session swap REMOVED: uYou uses AFHTTPSessionManager, which is
    // the delegate of its own session. Replacing the session with a plain
    // NSURLSession (delegate:nil) severed every AFNetworking callback —
    // downloads sat at "(null) | 0%" forever. The original foreground session
    // works; do not swap it out.
    %orig;
}
%end

// --- Prevent Idle Timer During Downloads (#813) ---
// Manage idle timer to prevent device from sleeping during active downloads.
// Previously the timer management was too aggressive - only managed during
// getLinksLocally. Now we manage it across the full download lifecycle.

static BOOL uYouDownloadIsActive = NO;
static NSInteger uYouActiveDownloadCount = 0;

// --- WebM audio -> M4A (#771, #465, #814, #1010) ---
// Since YouTube v19.22 adaptive audio can be WebM/Opus, which AVFoundation
// (uYou's audio metadata step and player) can't open. Convert it with the
// MobileFFmpeg build inside uYou.dylib (UYTMediaKit) off the main thread,
// then point uYou at the result. tmpAudioPath has NO setter (KVC on it
// throws, #1010): uYou derives it from audioFormat, so set audioFormat=@"m4a"
// and write the converted file exactly where uYou will then look.
static void UYTPrepareItemAudioThen(id uyouItem, void (^then)(void)) {
    NSString *audioPath = nil;
    @try { audioPath = [uyouItem valueForKey:@"tmpAudioPath"]; } @catch (NSException *e) {}
    BOOL exists = audioPath.length && [[NSFileManager defaultManager] fileExistsAtPath:audioPath];
    BOOL webm = exists && UYTFileLooksLikeWebm(audioPath);
    BOOL fakeName = exists && !webm && [audioPath.pathExtension.lowercaseString isEqualToString:@"webm"];
    if (!webm && !fakeName) { then(); return; }
    NSString *m4aPath = [[audioPath stringByDeletingPathExtension] stringByAppendingPathExtension:@"m4a"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        BOOL ok;
        if (webm) {
            ok = UYTFFAudioToM4A(audioPath, m4aPath);
        } else { // MP4 audio wearing a .webm name: just rename it
            [fm removeItemAtPath:m4aPath error:nil];
            ok = [fm moveItemAtPath:audioPath toPath:m4aPath error:nil];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (ok) {
                @try {
                    [uyouItem setValue:@"m4a" forKey:@"audioFormat"];
                    NSString *now = [uyouItem valueForKey:@"tmpAudioPath"];
                    if ([now isEqualToString:m4aPath]) {
                        [fm removeItemAtPath:audioPath error:nil];
                        UYTLog(@"[uYouPatches] item audio now %@", m4aPath.lastPathComponent);
                    } else {
                        UYTLog(@"[uYouPatches] tmpAudioPath is %@ after audioFormat=m4a, expected %@", now, m4aPath);
                    }
                } @catch (NSException *e) {
                    UYTLog(@"[uYouPatches] could not point item at converted audio: %@", e);
                }
            } else {
                UYTLog(@"[uYouPatches] WebM->M4A failed for %@", audioPath.lastPathComponent);
            }
            then();
        });
    });
}

// Video that is really MP4 but named after a "webm" videoFormat sends uYou
// down its MKV merge + libx264 re-encode path (slow, and AVFoundation-hostile
// names). Rename it to the .mp4 temp name and flip videoFormat so isMP4=YES
// and uYou does a plain stream-copy merge.
static void UYTNormalizeItemVideoIfMP4(id uyouItem) {
    @try {
        if ([[uyouItem valueForKey:@"isMP4"] boolValue]) return;
        NSString *videoPath = [uyouItem valueForKey:@"tmpVideoPath"];
        if (!videoPath.length || UYTProbeContainer(videoPath) != UYTContainerMP4) return;
        [uyouItem setValue:@"mp4" forKey:@"videoFormat"];
        NSString *mp4Path = [uyouItem valueForKey:@"tmpVideoPath"];
        if ([mp4Path isEqualToString:videoPath]) return;
        [[NSFileManager defaultManager] removeItemAtPath:mp4Path error:nil];
        if ([[NSFileManager defaultManager] moveItemAtPath:videoPath toPath:mp4Path error:nil])
            UYTLog(@"[uYouPatches] video is MP4 content; renamed to %@ (isMP4 now YES)", mp4Path.lastPathComponent);
    } @catch (NSException *e) {}
}

// Is the item's audio still WebM by content? If so uYou's AVFoundation steps
// would hang or fail, so finish it ourselves instead.
static BOOL UYTAudioStillWebm(id uyouItem) {
    @try {
        NSString *audioPath = [uyouItem valueForKey:@"tmpAudioPath"];
        return audioPath.length && [[NSFileManager defaultManager] fileExistsAtPath:audioPath] && UYTFileLooksLikeWebm(audioPath);
    } @catch (NSException *e) {
        return NO;
    }
}

%hook DownloadsManager
- (void)getLinksLocallyPlayerItem:(id)item videoID:(id)videoID sourceView:(id)sourceView isShorts:(BOOL)isShorts {
    %orig;
    // Start idle timer prevention when download setup begins
    uYouActiveDownloadCount++;
    if (!uYouDownloadIsActive) {
        uYouDownloadIsActive = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            [[UIApplication sharedApplication] setIdleTimerDisabled:YES];
        });
    }
}
%end

// --- Format Detection Fallback (#735, #814) ---
// uYou uses sub_12CE0E0 (black-box) to detect MP4 vs WebM. This can fail
// for newer YouTube stream formats. Provide a fallback based on MIME type
// and quality label inspection.

%hook uYouItem
- (BOOL)isMP4 {
    BOOL origResult = %orig;
    if (origResult) return YES;

    // Fallback: check typeAndQuality string for known MP4 indicators
    NSString *typeAndQuality = [self valueForKey:@"typeAndQuality"];
    if (!typeAndQuality) {
        // Also try qualityLabel as fallback
        typeAndQuality = self.qualityLabel;
    }

    if (typeAndQuality) {
        NSString *lower = [typeAndQuality lowercaseString];
        // YouTube muxed streams (lower qualities) are typically MP4
        if ([lower containsString:@"audio"] ||
            [lower containsString:@"mp4a"] ||
            [lower containsString:@"mp4v"] ||
            [lower containsString:@"mp4"] ||
            [lower containsString:@"avc1"] ||
            [lower containsString:@"video/mp4"]) {
            return YES;
        }
    }

    // Additional fallback: check the filePath extension
    NSString *filePath = self.filePath;
    if (filePath) {
        return [[filePath pathExtension] isEqualToString:@"mp4"];
    }

    return NO;
}
%end

// --- uYou's finalize steps: prepare inputs, then let uYou do its own work ---
// Before, these hooks replaced uYou's merge with our own AVFoundation merge
// (reading cachedVideoPath, the .dat cache - not the merge input) and on
// success only posted notifications: no DB row, no thumbnail, no cleanup,
// so finished files never showed up. Now uYou's own code always runs - it is
// what writes the DB row and removes the Downloading row - and
// UYTMonitorFinalize (DownloadPipeline.xm) logs the result and finishes the
// item itself only if uYou reports an error or stalls.
%hook DownloadsManager
- (void)addMetadataToAudioForDownloadItem:(id)item {
    id ui = nil;
    @try { ui = [item valueForKey:@"uYouItem"]; } @catch (NSException *e) {}
    UYTPrepareItemAudioThen(ui, ^{
        if (ui && UYTAudioStillWebm(ui)) { UYTManualFinalizeItem(ui, @"audio still WebM after conversion"); return; }
        UYTLog(@"[uYouPatches] addMetadataToAudio -> uYou (%@)", [[ui valueForKey:@"tmpAudioPath"] lastPathComponent]);
        @try { %orig; } @catch (NSException *e) {
            UYTLog(@"[uYouPatches] addMetadataToAudio threw %@", e);
            UYTManualFinalizeItem(ui, e.reason);
            return;
        }
        UYTMonitorFinalize(ui);
    });
}

- (void)mergeAudioWithVideoForDownloadItem:(id)item {
    id ui = nil;
    @try { ui = [item valueForKey:@"uYouItem"]; } @catch (NSException *e) {}
    UYTPrepareItemAudioThen(ui, ^{
        UYTNormalizeItemVideoIfMP4(ui);
        if (ui && UYTAudioStillWebm(ui)) { UYTManualFinalizeItem(ui, @"audio still WebM after conversion"); return; }
        UYTLog(@"[uYouPatches] mergeAudioWithVideo -> uYou (isMP4=%@ video=%@ audio=%@)", [ui valueForKey:@"isMP4"],
               [[ui valueForKey:@"tmpVideoPath"] lastPathComponent], [[ui valueForKey:@"tmpAudioPath"] lastPathComponent]);
        @try { %orig; } @catch (NSException *e) {
            UYTLog(@"[uYouPatches] mergeAudioWithVideo threw %@", e);
            UYTManualFinalizeItem(ui, e.reason);
            return;
        }
        UYTMonitorFinalize(ui);
    });
}

- (void)mergeAudioWithMP4VideoForDownloadItem:(id)item {
    id ui = nil;
    @try { ui = [item valueForKey:@"uYouItem"]; } @catch (NSException *e) {}
    UYTPrepareItemAudioThen(ui, ^{
        if (ui && UYTAudioStillWebm(ui)) { UYTManualFinalizeItem(ui, @"audio still WebM after conversion"); return; }
        @try { %orig; } @catch (NSException *e) {
            UYTLog(@"[uYouPatches] mergeAudioWithMP4Video threw %@", e);
            UYTManualFinalizeItem(ui, e.reason);
            return;
        }
        UYTMonitorFinalize(ui);
    });
}
%end

// --- File Access / Entitlement Error Recovery (#520) ---
// Some paid signing services strip file-access entitlements, so a move into
// uYou's folder can fail with a permission error. Only for that case, and
// only for uYou's own files, retry into Documents/uYou/Downloaded (the folder
// uYou's player reads). The old version caught every move in the app on any
// POSIX or "file exists" error and moved the file into Documents/Downloaded,
// where uYou never looks - a successful-looking move to the wrong place.
%hook NSFileManager
- (BOOL)moveItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error {
    NSError *localError = nil;
    BOOL result = %orig(srcPath, dstPath, &localError);
    if (error) *error = localError;
    if (result || !localError) return result;
    BOOL permission = localError.code == NSFileWriteNoPermissionError ||
        ([localError.domain isEqualToString:NSPOSIXErrorDomain] && (localError.code == EPERM || localError.code == EACCES));
    if (!permission || ![dstPath containsString:@"/uYou/"]) return result;
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) lastObject];
    NSString *fallback = [[docs stringByAppendingPathComponent:@"uYou/Downloaded"] stringByAppendingPathComponent:dstPath.lastPathComponent];
    if ([fallback isEqualToString:dstPath]) return result;
    [self createDirectoryAtPath:fallback.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    result = %orig(srcPath, fallback, error) || [self copyItemAtPath:srcPath toPath:fallback error:error];
    UYTLog(@"[uYouPatches] move to %@ denied; fallback %@ -> %d", dstPath, fallback, result);
    return result;
}

- (BOOL)copyItemAtPath:(NSString *)srcPath toPath:(NSString *)dstPath error:(NSError **)error {
    NSString *dstDir = [dstPath stringByDeletingLastPathComponent];
    if (dstDir.length && ![self fileExistsAtPath:dstDir]) {
        [self createDirectoryAtPath:dstDir withIntermediateDirectories:YES attributes:nil error:nil];
    }
    return %orig;
}
%end

// --- Idle Timer Restore on App Background (#813) ---
// Ensure idle timer is always restored when the app goes to background,
// regardless of download state. This prevents the device from staying
// awake indefinitely if a download completes while backgrounded.

%hook YTAppDelegate
- (void)applicationDidEnterBackground:(UIApplication *)application {
    if (uYouDownloadIsActive) {
        uYouDownloadIsActive = NO;
        uYouActiveDownloadCount = 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            [[UIApplication sharedApplication] setIdleTimerDisabled:NO];
        });
    }
    %orig;
}
%end

%end // gYouDownloadFixes

// uYou Speed Control Fixes - #681, #795
%group gYouSpeedFixes

// Persistent playback rate storage
static float uYouSavedPlaybackRate = 0.0f;

// --- Prevent Speed Reset During Video Transitions (#681) ---
// The speed controls fail after some time because YouTube resets the
// playback rate during video transitions. Hook the overlay to detect
// and re-apply the user's chosen speed.

%hook YTMainAppVideoPlayerOverlayViewController
- (void)setPlaybackRate:(CGFloat)rate {
    %orig(rate);

    // Save the rate if user explicitly set it (not a system reset to 1.0)
    if (rate != 1.0f) {
        uYouSavedPlaybackRate = rate;
        [[NSUserDefaults standardUserDefaults] setFloat:rate forKey:@"uYouSavedPlaybackRate"];
        [[NSUserDefaults standardUserDefaults] synchronize];
    }
}

- (CGFloat)currentPlaybackRate {
    CGFloat rate = %orig;

    // If rate is 1.0 but we have a saved rate, the system reset it
    // Re-apply the saved rate
    if (rate == 1.0f && uYouSavedPlaybackRate > 0.0f && uYouSavedPlaybackRate != 1.0f) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try {
                [self setPlaybackRate:uYouSavedPlaybackRate];
            } @catch (NSException *e) {
                HBLogWarn(@"[uYouPatches] Failed to restore playback rate: %@", e);
            }
        });
    }

    return rate;
}
%end

// --- Enforce Speed on Player VC Level (#681, #795) ---
// Hook the player view controller to ensure playback rate persists
// across video loads and player state changes.

%hook YTPlayerViewController
- (void)setPlaybackRate:(float)rate {
    %orig(rate);
    if (rate != 1.0f) {
        uYouSavedPlaybackRate = rate;
        [[NSUserDefaults standardUserDefaults] setFloat:rate forKey:@"uYouSavedPlaybackRate"];
        [[NSUserDefaults standardUserDefaults] synchronize];
    }
}

- (void)viewDidAppear:(BOOL)animated {
    %orig(animated);

    // Restore saved playback rate when player appears
    float savedRate = [[NSUserDefaults standardUserDefaults] floatForKey:@"uYouSavedPlaybackRate"];
    if (savedRate > 0.0f && savedRate != 1.0f) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try {
                [self setPlaybackRate:savedRate];
            } @catch (NSException *e) {
                HBLogWarn(@"[uYouPatches] Failed to restore playback rate on appear: %@", e);
            }
        });
    }
}
%end

// --- Hook the HAM Player to maintain rate (#681) ---
// YouTube's internal player sometimes resets rate. Intercept at the
// HAMPlayerInternal level to prevent unwanted resets.

%hook HAMPlayerInternal
- (void)setRate:(float)rate {
    // If we have a saved rate and this is a reset to 1.0, restore
    if (rate == 1.0f && uYouSavedPlaybackRate > 0.0f && uYouSavedPlaybackRate != 1.0f) {
        // Only block the reset if the player is actively playing (not pausing/resuming)
        float currentRate = [self rate];
        if (currentRate > 0.0f && currentRate != 1.0f) {
            // This looks like an unwanted reset, restore our rate
            %orig(uYouSavedPlaybackRate);
            return;
        }
    }
    %orig(rate);
}
%end

// --- Initialize saved rate from preferences ---
// static void uYouSpeedFixesInit() {
//     float saved = [[NSUserDefaults standardUserDefaults] floatForKey:@"uYouSavedPlaybackRate"];
//     if (saved > 0.0f) {
//         uYouSavedPlaybackRate = saved;
//     }
// }

%end // gYouSpeedFixes

%group gYouFullscreenFixes

// --- Fix Swipe-to-Exit Fullscreen When Related Videos Disabled (#57) ---
// Note: shouldShowAutonavEndscreen is already hooked in uYouPlus.xm (gSection5).
// Ensure the fullscreen engagement overlay doesn't block gestures
// when related videos are disabled
%hook YTFullScreenEngagementOverlayController
- (BOOL)isEnabled {
    // When noSuggestedVideo is enabled, completely disable the overlay
    // so it never appears and can't block swipe-to-dismiss
    if (IS_ENABLED(@"noSuggestedVideo_enabled")) {
        return NO;
    }

    // Also check repeatVideo - existing behavior
    return IS_ENABLED(@"repeatVideo") ? NO : %orig;
}
%end

// Prevent the "More Videos" / "Related Videos" overlay from blocking
// user interaction when it has no content to show
%hook YTFullScreenEngagementOverlayView
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    // If noSuggestedVideo is enabled, pass touches through (don't consume them)
    if (IS_ENABLED(@"noSuggestedVideo_enabled")) {
        [self.nextResponder touchesBegan:touches withEvent:event];
        return;
    }
    %orig;
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IS_ENABLED(@"noSuggestedVideo_enabled")) {
        [self.nextResponder touchesMoved:touches withEvent:event];
        return;
    }
    %orig;
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IS_ENABLED(@"noSuggestedVideo_enabled")) {
        [self.nextResponder touchesEnded:touches withEvent:event];
        return;
    }
    %orig;
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (IS_ENABLED(@"noSuggestedVideo_enabled")) {
        [self.nextResponder touchesCancelled:touches withEvent:event];
        return;
    }
    %orig;
}
%end

%end // gYouFullscreenFixes

// --- uYou "Reorder Tabs" integration ---------------------------------------
// Class is declared in uYouPlusThemes.h; category adds the init signature.
@interface settingsReorderTable (ReorderTabsIntegration)
- (instancetype)initWithTitle:(id)title items:(id)items defaultValues:(id)defaults key:(id)key header:(id)header footer:(id)footer;
@end

%group gReorderTabsIntegration
%hook settingsReorderTable
- (instancetype)initWithTitle:(id)title items:(id)items defaultValues:(id)defaults key:(id)key header:(id)header footer:(id)footer {
    if ([key isKindOfClass:[NSString class]] && [(NSString *)key isEqualToString:@"reorderedTabs"]) {
        @try {
            NSMutableArray *newItems = [items mutableCopy];
            NSMutableArray *newDefaults = [defaults mutableCopy];
            if (![newItems containsObject:@"Notifications"]) {
                [newItems addObject:@"Notifications"];
                [newDefaults addObject:@"FEnotifications_inbox"];
            }
            return %orig(title, newItems, newDefaults, key, header, footer);
        } @catch (NSException *e) {
            HBLogWarn(@"[uYouPatches] Reorder Tabs Notifications injection failed: %@", e);
        }
    }
    return %orig;
}
%end
%end

%ctor {
    // Load saved playback rate
    float savedRate = [[NSUserDefaults standardUserDefaults] floatForKey:@"uYouSavedPlaybackRate"];
    if (savedRate > 0.0f) {
        uYouSavedPlaybackRate = savedRate;
    }

    // Always initialize core uYou fixes
    %init(gYouFixes);

    // Notifications row in uYou's Reorder Tabs table
    if (%c(settingsReorderTable)) {
        %init(gReorderTabsIntegration);
    }

    // Varispeed fallback: only when YTPlayerViewController really implements
    // varispeedController (otherwise %orig would be NULL -> null-IMP crash).
    Class playerVCClass = %c(YTPlayerViewController);
    if (playerVCClass && [playerVCClass instancesRespondToSelector:@selector(varispeedController)]) {
        %init(gVarispeedFallbackFix);
    }

    // Initialize download fixes when uYou downloads are enabled
    if (IS_ENABLED(kReplaceYTDownloadWithuYou)) {
        %init(gYouDownloadFixes);
    }

    // Speed fixes: only register when EVERY hooked selector exists on this
    // YouTube build. Hooking a missing selector silently adds it, making
    // respondsToSelector: lie; the next caller then dies with
    // "unrecognized selector sent to instance" (the startup SIGABRT).
    Class overlayVCClass = %c(YTMainAppVideoPlayerOverlayViewController);
    Class hamPlayerClass = %c(HAMPlayerInternal);
    BOOL speedFixesSafe =
        overlayVCClass != nil &&
        [overlayVCClass instancesRespondToSelector:@selector(setPlaybackRate:)] &&
        [overlayVCClass instancesRespondToSelector:@selector(currentPlaybackRate)] &&
        playerVCClass != nil &&
        [playerVCClass instancesRespondToSelector:@selector(setPlaybackRate:)] &&
        hamPlayerClass != nil &&
        [hamPlayerClass instancesRespondToSelector:@selector(setRate:)] &&
        [hamPlayerClass instancesRespondToSelector:@selector(rate)];
    if (speedFixesSafe) {
        %init(gYouSpeedFixes);
    } else {
        HBLogWarn(@"[uYouPatches] Skipping gYouSpeedFixes: playback-rate selectors missing on this YouTube build");
    }

    // Initialize fullscreen fixes (always active when noSuggestedVideo is used)
    %init(gYouFullscreenFixes);
}
