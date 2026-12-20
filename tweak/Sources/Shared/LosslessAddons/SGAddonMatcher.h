// Whether an add-on's search row is the song Spotify is playing, and what to search for in the first place: BitChord's
// TrackMatcher (BitChordKit/Sources/Sources/TrackMatcher.swift), rule for rule, with lalith14's fork's two-script
// titles. A title is taken apart into its words (must agree), its version markers, remix, live, acoustic (must agree
// both ways) and its context, the asides thrown away with the brackets (only a tie-break). Artist and length are then
// checked against that. Nothing passing means the add-on does not have the song: never a different song.
#import <Foundation/Foundation.h>

// The searches to make, best first: the title without its packaging and the first artist, then the title alone, then
// each half of a title printed in two scripts.
NSArray<NSString *> *SGAddonQueries(NSString *title, NSString *artist);
// The rows of `rows` that are this song, most confident first. `duration` is Spotify's, in seconds, 0 when unknown;
// a row stating a length further than `maxDrift` seconds from it is another recording.
NSArray<NSDictionary *> *SGAddonRanked(NSArray<NSDictionary *> *rows, NSString *title, NSString *artist,
                                        double duration, double maxDrift);
// A row's length in seconds, 0 when it gives none.
double SGAddonRowDuration(NSDictionary *row);
// A row's text field, or @"".
NSString *SGAddonRowText(NSDictionary *row, NSString *key);
