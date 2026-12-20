// Lossless add-ons: when the song playing (or one coming up) has no FLAC or ALAC file in the Lossless folder, the
// add-ons the listener added are asked for one, one at a time in their order, and the copy found is downloaded into
// the folder, where Shared/Lossless plays it in place of Spotify's sound exactly as it plays a file put there by hand.
//
// An add-on is an HTTP server answering /manifest.json, /search?q= and /stream/{id} with JSON (BitChord's add-on
// protocol). It is told the song's title, artist and length and nothing else.
//
// Ported from BitChord (github.com/K007-K/BitChord, GPL-3.0), with the add-on changes of lalith14's fork
// (github.com/lalith14/BitChord): one add-on at a time, a rest after "too many requests", the fake-lossless size check
// and two-script titles (the last two credited there to tcvrf1266-cell's and hajimAIM's BitChord-iOS forks).
#import <Foundation/Foundation.h>

@class SPTPlayerState, UIViewController;

#define SGKeyLosslessAddons @"spotifyglass.lossless.addons"                  // off unless set
// 0: the song starts on Spotify's sound and switches once the file is in; 1: a song starting without its file
// waits for it, paused, for up to SGKeyLosslessAddonsWait seconds.
#define SGKeyLosslessAddonsStart @"spotifyglass.lossless.addons.start"
#define SGKeyLosslessAddonsWait @"spotifyglass.lossless.addons.wait"         // seconds, 15 unless set
#define SGKeyLosslessAddonsAhead @"spotifyglass.lossless.addons.ahead"       // songs fetched ahead, 2 unless set
#define SGKeyLosslessAddonsWiFiOnly @"spotifyglass.lossless.addons.wifiOnly" // off unless set
#define SGKeyLosslessAddonsCap @"spotifyglass.lossless.addons.cap"           // index into SGLosslessAddonsCaps()

// Main thread, from Shared/Lossless's coordinator whenever the song playing or the one after it changes, or the
// folder does. Asks for the files missing, and pauses or resumes for Wait for lossless.
void SGLosslessAddonsReconcile(SPTPlayerState *state);
// Main thread: the coordinator gave up lining `path` up with the song `uri` (its sound is another recording). A file
// an add-on gave is deleted and that song is not asked for again for a week.
void SGLosslessAddonsFileFailed(NSString *uri, NSString *path);
// Any thread: `path` now plays in place of the song `uri`, from `fileSeconds` into the file.
void SGLosslessAddonsPlaying(NSString *uri, NSString *path, double fileSeconds);

// Settings.
UIViewController *SGLosslessAddonsSettingsPage(void);
// For the row that opens the page: "Off", or how many add-ons are on.
NSString *SGLosslessAddonsSummary(void);
// The storage limits offered, in bytes, in the order SGKeyLosslessAddonsCap indexes them.
NSArray<NSNumber *> *SGLosslessAddonsCaps(void);
