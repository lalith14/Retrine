// Ported from BitChord's TrackMatcher.swift (GPL-3.0); see SGAddonMatcher.h.
#import "SGAddonMatcher.h"

static NSRegularExpression *pattern(NSString *text) {
    NSError *error = nil;
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:text options:0 error:&error];
    if (!regex) NSLog(@"[spotifyglass] lossless add-ons: bad pattern %@: %@", text, error);
    return regex;
}

static NSRegularExpression *bracketed, *dashes, *featuring, *wordSplit, *nonAlnum, *artistSeparators;
static NSSet<NSString *> *versionWords, *neutralSegments, *noiseWords, *trailingNoise, *joiningWords;

static void prepare(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bracketed = pattern(@"[(\\[]([^()\\[\\]]*)[)\\]]");
        dashes = pattern(@"\\s+[-–—|]+\\s+");
        featuring = pattern(@"\\b(feat|ft|featuring|with)\\b.*");
        wordSplit = pattern(@"[\\s.·]+");
        nonAlnum = pattern(@"[^\\p{L}\\p{M}\\p{N}]");
        artistSeparators = pattern(@"\\s*(?:[,&/;·|]|\\band\\b|\\bx\\b|\\bvs\\.?\\b|\\bfeat\\.?\\b|\\bft\\.?\\b|\\bfeaturing\\b|\\bwith\\b)\\s*");
        versionWords = [NSSet setWithArray:@[
            @"remix", @"remixes", @"rmx", @"refix", @"flip", @"bootleg", @"mashup", @"medley",
            @"live", @"concert", @"unplugged", @"acoustic", @"instrumental", @"karaoke",
            @"vocals", @"vocal", @"acapella", @"acappella", @"backing", @"stems", @"stem",
            @"cover", @"demo", @"reprise", @"remake", @"rework", @"extended", @"edit",
            @"version", @"mix", @"dub", @"vip", @"session", @"sessions",
            @"sped", @"slowed", @"reverb", @"nightcore", @"lofi", @"orchestral", @"symphonic",
            @"part", @"pt", @"chapter"]];
        neutralSegments = [NSSet setWithArray:@[
            @"albumversion", @"originalversion", @"originalmix", @"singleversion",
            @"radioversion", @"radioedit", @"stereoversion", @"monoversion",
            @"studioversion", @"fullversion", @"standardversion", @"explicitversion",
            @"deluxeversion", @"originaltrack"]];
        noiseWords = [NSSet setWithArray:@[
            @"official", @"video", @"audio", @"lyrics", @"lyric", @"lyrical", @"visualizer",
            @"song", @"songs", @"full", @"music", @"the", @"and", @"from", @"feat", @"ft",
            @"featuring", @"with", @"new", @"latest", @"free", @"download", @"remaster",
            @"remastered", @"explicit", @"clean", @"bonus", @"track", @"deluxe", @"original",
            @"album", @"single", @"hd", @"hq", @"4k", @"mp3"]];
        trailingNoise = [NSSet setWithArray:@[
            @"song", @"songs", @"video", @"audio", @"lyrics", @"lyric", @"lyrical",
            @"official", @"full", @"hd", @"hq", @"4k", @"mp3", @"ost", @"soundtrack"]];
        joiningWords = [NSSet setWithObject:@"and"];
    });
}

// Weights, as BitChord's.
static const NSInteger kBase = 100, kArtistExact = 25, kArtistShared = 10, kCreditsDisagree = -30;
static const NSInteger kDurationTight = 40, kDurationLoose = 15, kContextShared = 20;
static const double kCreditOverride = 2, kDurationTightSeconds = 3;

#pragma mark - text

static NSArray<NSString *> *split(NSRegularExpression *regex, NSString *text) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    __block NSUInteger cursor = 0;
    [regex enumerateMatchesInString:text options:0 range:NSMakeRange(0, text.length)
                         usingBlock:^(NSTextCheckingResult *match, NSMatchingFlags flags, BOOL *stop) {
        [parts addObject:[text substringWithRange:NSMakeRange(cursor, match.range.location - cursor)]];
        cursor = NSMaxRange(match.range);
    }];
    [parts addObject:[text substringFromIndex:cursor]];
    return parts;
}

static NSString *replacing(NSRegularExpression *regex, NSString *text, NSString *with) {
    return [regex stringByReplacingMatchesInString:text options:0 range:NSMakeRange(0, text.length) withTemplate:with];
}

static NSString *stripped(NSString *word) {
    return replacing(nonAlnum, word, @"");
}

static NSArray<NSString *> *plainWords(NSString *text) {
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    for (NSString *part in split(wordSplit, text)) {
        NSString *word = stripped(part);
        if (word.length) [words addObject:word];
    }
    return words;
}

// The title words of `text`: letters, marks and digits only, joining words dropped.
static NSArray<NSString *> *wordsOf(NSString *text) {
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    for (NSString *word in plainWords(text)) if (![joiningWords containsObject:word]) [words addObject:word];
    return words;
}

typedef NS_ENUM(NSInteger, SGScript) { SGScriptNone, SGScriptLatin, SGScriptOther, SGScriptMixed };

// Which script the letters of an already-stripped string are in. Digits don't count.
static SGScript scriptOf(NSString *text) {
    NSCharacterSet *letters = NSCharacterSet.letterCharacterSet;
    BOOL latin = NO, other = NO;
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c < 128) {
            if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) latin = YES;
        } else if ([letters characterIsMember:c] || CFStringIsSurrogateHighCharacter(c)) {
            other = YES;
        }
    }
    if (latin && other) return SGScriptMixed;
    if (latin) return SGScriptLatin;
    return other ? SGScriptOther : SGScriptNone;
}

static NSString *trimmed(NSString *text) {
    return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

#pragma mark - title

@interface SGTitleParts : NSObject
@property (nonatomic, copy) NSArray<NSString *> *words;
@property (nonatomic, copy) NSString *core;
@property (nonatomic, copy) NSArray<NSString *> *versions;   // sorted
@property (nonatomic, copy) NSSet<NSString *> *context;
@property (nonatomic, copy) NSArray<NSArray<NSString *> *> *scriptHalves;
// `core` and the core of each script half: any of them is this title.
@property (nonatomic, readonly) NSSet<NSString *> *cores;
@end
@implementation SGTitleParts
- (NSSet<NSString *> *)cores {
    NSMutableSet *cores = [NSMutableSet setWithObject:self.core];
    for (NSArray *half in self.scriptHalves) [cores addObject:[half componentsJoinedByString:@""]];
    return cores;
}
@end

// Whether `text` is nothing but (part of) `artist`: the "Artist - Title" upload shape.
static BOOL isArtistName(NSString *text, NSString *artist) {
    if (!trimmed(artist).length) return NO;
    NSArray *words = plainWords(text);
    if (!words.count) return NO;
    NSSet *credited = [NSSet setWithArray:plainWords(artist.lowercaseString)];
    for (NSString *word in words) if (![credited containsObject:word]) return NO;
    return YES;
}

// Files one dropped segment under versions or context. A segment naming a take is identity; everything else is
// packaging. Album Version, Radio Edit and friends read like takes and describe the ordinary release.
static void classify(NSString *segment, NSMutableSet *versions, NSMutableSet *context) {
    NSArray<NSString *> *words = plainWords(segment);
    if (!words.count || [neutralSegments containsObject:[words componentsJoinedByString:@""]]) return;
    NSMutableArray *marks = [NSMutableArray array];
    for (NSString *word in words) if ([versionWords containsObject:word]) [marks addObject:word];
    if (marks.count) {
        [versions addObjectsFromArray:marks];
        return;
    }
    for (NSString *word in words) if (word.length > 2 && ![noiseWords containsObject:word]) [context addObject:word];
}

static SGTitleParts *parseTitle(NSString *raw, NSString *artist) {
    prepare();
    NSMutableSet *versions = [NSMutableSet set], *context = [NSMutableSet set];
    NSString *text = [raw.lowercaseString stringByReplacingOccurrencesOfString:@"&" withString:@" and "];

    // Bracketed asides, innermost first: (From "Satyamev Jayate"), [Official Audio].
    for (int pass = 0; pass < 3; pass++) {
        NSArray<NSTextCheckingResult *> *matches = [bracketed matchesInString:text options:0 range:NSMakeRange(0, text.length)];
        if (!matches.count) break;
        NSMutableString *rebuilt = [NSMutableString string];
        NSUInteger cursor = 0;
        for (NSTextCheckingResult *match in matches) {
            [rebuilt appendString:[text substringWithRange:NSMakeRange(cursor, match.range.location - cursor)]];
            classify([text substringWithRange:[match rangeAtIndex:1]], versions, context);
            [rebuilt appendString:@" "];
            cursor = NSMaxRange(match.range);
        }
        [rebuilt appendString:[text substringFromIndex:cursor]];
        text = rebuilt;
    }
    // An unbalanced bracket, a title cut off mid-aside, takes the rest of the line with it.
    NSRange open = [text rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"(["]];
    if (open.location != NSNotFound) {
        classify([text substringFromIndex:open.location], versions, context);
        text = [text substringToIndex:open.location];
    }

    // A title and its transliteration either side of a dash: Kannaana Kanne - கண்ணான கண்ணே. Recorded before the dash
    // pass below drops one of them, and only when one half is all Latin and the other has no Latin letters at all,
    // so "Song - 2011 Remaster" is not this. (lalith14's fork, after hajimAIM's BitChord-iOS fork.)
    NSMutableArray<NSArray<NSString *> *> *halves = [NSMutableArray array];
    for (NSString *part in split(dashes, text)) {
        NSArray *words = wordsOf(part);
        if (words.count && !isArtistName([words componentsJoinedByString:@" "], artist)) [halves addObject:words];
    }
    NSArray *scriptHalves = @[];
    if (halves.count == 2) {
        SGScript a = scriptOf([halves[0] componentsJoinedByString:@""]), b = scriptOf([halves[1] componentsJoinedByString:@""]);
        if ((a == SGScriptLatin && b == SGScriptOther) || (a == SGScriptOther && b == SGScriptLatin)) scriptHalves = halves;
    }

    // Dash- and pipe-separated tails: "Paniyon Sa - Satyamev Jayate", "Song | Official Video". The "Artist - Title"
    // upload convention inverts it, so a head that is just the artist's name hands over to the tail.
    for (int pass = 0; pass < 3; pass++) {
        NSTextCheckingResult *match = [dashes firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
        if (!match) break;
        NSString *head = [text substringToIndex:match.range.location];
        NSString *tail = [text substringFromIndex:NSMaxRange(match.range)];
        if (isArtistName(head, artist)) {
            classify(head, versions, context);
            text = tail;
        } else {
            classify(tail, versions, context);
            text = head;
        }
    }

    // A feat. credit belongs to the artist field wherever a catalogue prints it.
    text = replacing(featuring, text, @" ");

    NSMutableArray<NSString *> *words = [wordsOf(text) mutableCopy];
    // "Paniyon Sa Full Song", "Tum Hi Ho Audio": an unbracketed trailing label. Never stripped to nothing.
    while (words.count > 1 && [trailingNoise containsObject:words.lastObject]) [words removeLastObject];

    SGTitleParts *parts = [SGTitleParts new];
    parts.words = words;
    parts.core = [words componentsJoinedByString:@""];
    parts.versions = [versions.allObjects sortedArrayUsingSelector:@selector(compare:)];
    parts.context = context;
    parts.scriptHalves = scriptHalves;
    return parts;
}

// Whether two titles share a core: the whole title, or one script's half of it.
static BOOL sameTitle(SGTitleParts *wanted, SGTitleParts *got) {
    if (!wanted.core.length || !got.core.length) return NO;
    NSSet *theirs = got.cores;
    for (NSString *core in wanted.cores) if (core.length && [theirs containsObject:core]) return YES;
    return NO;
}

#pragma mark - artist

// The credited artists, each as its own list of words, so containment is checked on whole names ("Queen" is not one
// of Queensrÿche's). Single letters go: "A. R. Rahman" is "AR Rahman".
static NSSet<NSArray<NSString *> *> *artistNames(NSString *value) {
    prepare();
    NSMutableSet *names = [NSMutableSet set];
    for (NSString *name in split(artistSeparators, value.lowercaseString)) {
        NSMutableArray *words = [NSMutableArray array];
        for (NSString *word in plainWords(name)) if (word.length > 1) [words addObject:word];
        if (words.count) [names addObject:words];
    }
    return names;
}

// Whether `outer` holds `inner` as a run of whole words.
static BOOL runOf(NSArray<NSString *> *outer, NSArray<NSString *> *inner) {
    if (!inner.count || inner.count > outer.count) return NO;
    for (NSUInteger start = 0; start + inner.count <= outer.count; start++) {
        if ([[outer subarrayWithRange:NSMakeRange(start, inner.count)] isEqualToArray:inner]) return YES;
    }
    return NO;
}

static BOOL shares(NSSet<NSArray<NSString *> *> *want, NSSet<NSArray<NSString *> *> *have) {
    for (NSArray *w in want) for (NSArray *h in have) if (runOf(w, h) || runOf(h, w)) return YES;
    return NO;
}

static SGScript scriptOfNames(NSSet<NSArray<NSString *> *> *names) {
    NSMutableString *all = [NSMutableString string];
    for (NSArray *name in names) [all appendString:[name componentsJoinedByString:@""]];
    return scriptOf(all);
}

// Points for the credit agreeing; NO when it disagrees. A partial credit must survive (a duet's "Atif Aslam" and
// "Atif Aslam, Tulsi Kumar" are one recording) and a side with no credit scores zero. "அனிருத்" and "Anirudh" are one
// artist no letter-by-letter comparison can see, so a credit in one script against one in the other is no evidence
// either way (lalith14's fork).
static BOOL artistScore(NSString *wanted, NSString *got, NSInteger *score) {
    NSSet *want = artistNames(wanted), *have = artistNames(got);
    if (!want.count || !have.count) { *score = 0; return YES; }
    if (shares(want, have)) { *score = [want isEqualToSet:have] ? kArtistExact : kArtistShared; return YES; }
    SGScript a = scriptOfNames(want), b = scriptOfNames(have);
    if ((a == SGScriptLatin && b == SGScriptOther) || (a == SGScriptOther && b == SGScriptLatin)) { *score = 0; return YES; }
    return NO;
}

static NSString *primaryArtist(NSString *artist) {
    prepare();
    return trimmed(split(artistSeparators, artist.lowercaseString).firstObject ?: @"");
}

#pragma mark - rows

NSString *SGAddonRowText(NSDictionary *row, NSString *key) {
    if (![row isKindOfClass:NSDictionary.class]) return @"";
    id value = row[key];
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) return [value stringValue];
    return @"";
}

double SGAddonRowDuration(NSDictionary *row) {
    id value = row[@"duration"];
    double seconds = [value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class] ? [value doubleValue] : 0;
    return isfinite(seconds) && seconds > 0 ? seconds : 0;
}

NSArray<NSString *> *SGAddonQueries(NSString *title, NSString *artist) {
    SGTitleParts *parts = parseTitle(title, artist);
    NSString *searchable = trimmed([[parts.words arrayByAddingObjectsFromArray:parts.versions] componentsJoinedByString:@" "]);
    if (!searchable.length) return @[];
    NSString *first = primaryArtist(artist);
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    if (first.length) [out addObject:[NSString stringWithFormat:@"%@ %@", searchable, first]];
    [out addObject:searchable];
    for (NSArray *half in parts.scriptHalves) {
        [out addObject:[[half arrayByAddingObjectsFromArray:parts.versions] componentsJoinedByString:@" "]];
    }
    NSMutableOrderedSet *seen = [NSMutableOrderedSet orderedSet];
    for (NSString *query in out) if (trimmed(query).length) [seen addObject:query];
    return seen.array;
}

NSArray<NSDictionary *> *SGAddonRanked(NSArray<NSDictionary *> *rows, NSString *title, NSString *artist,
                                        double duration, double maxDrift) {
    SGTitleParts *wanted = parseTitle(title, artist);
    NSMutableArray<NSArray *> *scored = [NSMutableArray array], *credited = [NSMutableArray array];
    for (NSDictionary *row in rows) {
        if (![row isKindOfClass:NSDictionary.class]) continue;
        NSString *rowArtist = SGAddonRowText(row, @"artist");
        SGTitleParts *got = parseTitle(SGAddonRowText(row, @"title"), rowArtist);
        if (!sameTitle(wanted, got)) continue;
        // Both ways: the album cut must not land on the live take, nor the reverse.
        if (![wanted.versions isEqualToArray:got.versions]) continue;
        double length = SGAddonRowDuration(row);
        NSInteger durationPoints = 0;
        if (duration > 0 && length > 0) {
            double drift = fabs(duration - length);
            if (drift > maxDrift) continue;
            durationPoints = drift <= kDurationTightSeconds ? kDurationTight : kDurationLoose;
        }
        NSInteger artistPoints = 0;
        BOOL byCredit = artistScore(artist, rowArtist, &artistPoints);
        if (!byCredit) {
            // Credits naming different people can describe the same master from different ends (the composer, the
            // singer): a runtime agreeing to the second stands in, at a penalty. Nothing else does.
            if (!(duration > 0 && length > 0 && fabs(duration - length) <= kCreditOverride)) continue;
            artistPoints = kCreditsDisagree;
        }
        NSInteger context = [wanted.context intersectsSet:got.context] ? kContextShared : 0;
        NSArray *entry = @[row, @(kBase + artistPoints + durationPoints + context), @(scored.count)];
        [scored addObject:entry];
        if (byCredit) [credited addObject:entry];
    }
    // If anything carries the requested artist, rows crediting someone else leave contention.
    NSArray<NSArray *> *pool = credited.count ? credited : scored;
    NSArray<NSArray *> *sorted = [pool sortedArrayUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        NSInteger sa = [a[1] integerValue], sb = [b[1] integerValue];
        if (sa != sb) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
        return [a[2] compare:b[2]];
    }];
    NSMutableArray<NSDictionary *> *out = [NSMutableArray arrayWithCapacity:sorted.count];
    for (NSArray *entry in sorted) [out addObject:entry[0]];
    return out;
}
