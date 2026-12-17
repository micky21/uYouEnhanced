// SABR (server-driven adaptive bitrate over UMP) download engine for
// YouTube 21.29.3+, where innertube returns no stream URL at all.
//
// The engine captures YouTube's own signed `videoplayback` POST while a video
// plays, tags it with that video's ID, and replays modified copies to pull
// one H.264 video track and one AAC audio track. It returns the raw track
// files; DownloadPipeline.xm turns them into uYou's own temp files and lets
// uYou finish the download natively.

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

// YES if a non-expired capture exists for exactly this video (or, when the
// player-ID hook isn't firing at all, an untagged one).
BOOL UYTSABRHasValidCaptureForVideoID(NSString * _Nullable videoID);

// YES if anything has been captured this session, for any video.
BOOL UYTSABRHasAnyCapture(void);

// Downloads the tracks. videoPath is nil when audioOnly. Paths are fresh files
// in NSTemporaryDirectory(); the caller owns them. Concurrent calls for the
// same video+mode share one download. Callbacks run on the main queue.
void UYTSABRDownloadTracks(NSString *videoID, BOOL audioOnly,
                           void (^_Nullable progress)(double fractionComplete, unsigned long long bytesDownloaded),
                           void (^completion)(NSString * _Nullable videoPath, NSString * _Nullable audioPath, NSString * _Nullable error));

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
