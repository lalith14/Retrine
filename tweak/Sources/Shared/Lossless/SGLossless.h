// Lossless: a local FLAC or ALAC file of the same recording plays in place of Spotify's sound.
//
//     SGLosslessEngine.m   finds where Spotify plays in the file by matching its sound, and swaps the file in
//     SGLosslessStore.m    which file belongs to which Spotify track
//     Lossless.x           anchors again at each track start, seek or resume (the switch below)
//     SGSourceEvents.x     drops the anchor at a seek, skip, pause or route change
#import <Foundation/Foundation.h>
#import "Shared/Player/SpeedPitch.h"

#define SGKeyLossless @"spotifyglass.lossless"   // off unless set

NS_ASSUME_NONNULL_BEGIN
// Off the main and render threads; blocks about 4 s while it records Spotify's sound. Decodes `path` once and keeps
// it until another path or SGLosslessStop(YES). The search looks within 8 s of hintSeconds, or the whole file when
// hintSeconds is negative. Nil with *error when Spotify's sound does not match the file or the source changed.
NSDictionary *_Nullable SGLosslessAnchor(NSString *path, double hintSeconds, NSString *_Nullable *_Nonnull error);
// Arms observation before reading source state. On Unknown, retains onFirstSounding for a single
// Unknown -> Sounding wake of that lifetime; the callback returns YES if it takes over the observer.
SGPlayerSourceState SGLosslessObserveSource(uint64_t *_Nullable lifetime, BOOL (^_Nullable onFirstSounding)(uint64_t lifetime));
void SGLosslessStopObservingSource(void);
// Installs the selector before returning the token and its source epoch.
uint64_t SGLosslessReserve(uint64_t *epoch);
BOOL SGLosslessCurrent(uint64_t token, uint64_t epoch);
// A zero token with release drops the retained search only if no attempt owns it.
void SGLosslessCancel(uint64_t token, BOOL release);
NSDictionary *_Nullable SGLosslessAnchorReserved(uint64_t token, uint64_t epoch, NSString *path, double hintSeconds,
                                                 NSString *_Nullable *_Nonnull error);
// Off-render discontinuity. Wakes only an attempt from an earlier source epoch.
void SGLosslessSourceChanged(void);
FOUNDATION_EXPORT NSNotificationName const SGLosslessWriterFailed; // main, object: retired token
FOUNDATION_EXPORT NSNotificationName const SGLosslessSourceDidChange;
// Off the main thread: the offset in frames between Spotify's sound and the file where the anchor puts it.
NSDictionary *_Nullable SGLosslessCheck(NSString *_Nullable *_Nonnull error);
// The coordinator's serial queue for the Lossless folder (SGLosslessStore.h), set once at launch and nil while
// Lossless files is off. Shared/LosslessAddons puts the files it downloads in the folder on it.
dispatch_queue_t _Nullable SGLosslessStoreQueue(void);
// Spotify's own sound again; `release` also frees the decoded file.
void SGLosslessStop(BOOL release);
// Whether the file plays now: anchored, and nothing has changed the source since.
BOOL SGLosslessPlaying(void);
NS_ASSUME_NONNULL_END
