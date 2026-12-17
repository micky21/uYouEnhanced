// Media helpers for the download pipeline.
//
// FFmpeg: uYou.dylib already statically contains a full MobileFFmpeg build
// (FFmpeg 4.x, GPL: libx264, libvpx, opus, aac_at, VideoToolbox) - confirmed
// from the binary: class MobileFFmpeg, +executeWithArguments:, and uYou's
// own "-c:v libx264" MKV->MP4 command. These helpers call that copy at
// runtime, so the IPA needs no second FFmpeg (FFmpegKit would add tens of MB
// and a 30-90 min CI build for the same codecs).

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

typedef NS_ENUM(NSInteger, UYTContainer) {
    UYTContainerUnknown = 0,
    UYTContainerMP4,   // ISO-BMFF: 'ftyp' (or a bare fragment: 'moof'/'styp'/'sidx')
    UYTContainerWebM,  // EBML magic 1A 45 DF A3
    UYTContainerOgg,
};

// Container from the file's first bytes, never its extension.
UYTContainer UYTProbeContainer(NSString * _Nullable path);
// WebM/Ogg by content; falls back to the extension only if unreadable.
BOOL UYTFileLooksLikeWebm(NSString * _Nullable path);

// YES if uYou's MobileFFmpeg class is loaded in this process.
BOOL UYTFFAvailable(void);
// Runs one ffmpeg command synchronously (never call on the main thread).
// Calls are serialized. Returns ffmpeg's rc, or -1 if FFmpeg is unavailable.
int UYTFFRun(NSArray<NSString *> *arguments);

// Rewrites any ISO-BMFF/WebM input as a progressive MP4 with the moov atom
// first, stream copy (no re-encode). SABR tracks are fragmented MP4.
BOOL UYTFFRemuxToMP4(NSString *input, NSString *output);
// One video + one audio input into a progressive MP4, stream copy.
BOOL UYTFFMergeToMP4(NSString *videoInput, NSString *audioInput, NSString *output);
// Audio into an .m4a AVFoundation can open: stream copy when already AAC,
// otherwise (Opus/Vorbis) an AAC transcode.
BOOL UYTFFAudioToM4A(NSString *input, NSString *output);
// Last resort for video AVFoundation can't decode (e.g. VP9): H.264 via the
// hardware encoder, libx264 if that fails. Audio is copied/converted to AAC.
BOOL UYTFFTranscodeToH264MP4(NSString *input, NSString *output);

// AVFoundation's own verdict: the file opens, is playable, has a duration
// and a video track (needVideo) or an audio track (!needVideo).
BOOL UYTAssetIsPlayable(NSString * _Nullable path, BOOL needVideo);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_END
