// Settings: a Mod Settings row at the end of Spotify's settings list opens the mod's own page, its rows
// grouped by purpose under six headings, below any signing or environment warnings. The
// same row leads the side drawer's list (trees/test6.txt), above Your plan, so the page is a tap from
// Home, and holding Home on the tab bar opens it too. The tweaks read the switches when they run, so a
// change shows after Spotify restarts; the tab editor on the Tab bar page applies as soon as the bar lays
// out again.
//
// Tree (trees/settings.txt): SettingsListViewController.view > SettingsListCollectionView of
//   Element_List cells 402x56: 24pt icon at x 12, 13pt white title and 11pt gray subtitle at
//   x 48, 12pt chevron on the right. A pushed page (trees/settings notifications opened.txt) is a
//   UITableView bg #121212: header with an 11pt gray description at (16, 24), 53pt cells with the
#import <os/lock.h>
#import <stdatomic.h>
#import "Core/SGCore.h"
#import "Settings/SGPage.h"
#import "Settings/SGPageStyle.h"
#import "Settings/SGModPage.h"
#import "Settings/SGSettingsIndex.h"
#import "Native/Home/Home.h"
#import "Native/Playlist/Playlist.h"
#import "Native/Album/Album.h"
#import "Native/Artist/Artist.h"
#import "Redesigned/Home/Home.h"
#import "Shared/AdBlock/AdBlock.h"
#import "Shared/Flags/Flags.h"
#import "Shared/AudioEffects/AudioEffectsPage.h"
#import "Shared/AutoMix/AutoMix.h"
#import "Shared/LiveActivity/LiveActivity.h"
#import "Shared/ListeningStats/ListeningStats.h"
#import "Shared/HeadGestures/HeadGestures.h"
#import "Shared/Player/PlayerSettings.h"
#import "Shared/Player/DJQueue.h"
#import "Shared/Sing/Sing.h"
#if SG_CLOVER
#import "Shared/ShaderPort/SGShaderPort.h"
#endif
#import "Shared/Haptics/Haptics.h"
#import "Shared/AnimatedArtwork/AnimatedArtwork.h"
#import "Shared/LockScreenLyrics/LockScreenLyrics.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/LyricsTranslation/LyricsTranslation.h"
#import "Redesigned/Album/SGRCoverBeside.h"
#import "Shared/LyricsPiP/LyricsPiP.h"
#import "Shared/Lossless/SGLossless.h"
#import "Shared/ArtistBlock/ArtistBlock.h"
#import "Core/SGOptionalWork.h"
#if SG_WIREGUARD
#import "Shared/WireGuard/SGWGSettingsController.h"
#import "Shared/WireGuard/SGWGCore.h"
#endif
#import "App/About/About.h"
#import "App/Onboarding/Onboarding.h"
#import "Redesigned/Album/Album.h"
#import "Redesigned/Artist/Artist.h"
#import "Redesigned/Playlist/Playlist.h"
#import "Pages.h"

static atomic_bool sg_flagOverrideCountDirty = true;
static _Atomic(NSUInteger) sg_flagOverrideCount;

static NSUInteger cachedFlagOverrideCount(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification
                                                        object:nil
                                                         queue:nil
                                                    usingBlock:^(NSNotification *note) {
            atomic_store_explicit(&sg_flagOverrideCountDirty, true, memory_order_release);
        }];
    });
    if (!atomic_load_explicit(&sg_flagOverrideCountDirty, memory_order_acquire))
        return atomic_load_explicit(&sg_flagOverrideCount, memory_order_acquire);
    atomic_store_explicit(&sg_flagOverrideCountDirty, false, memory_order_release);
    NSUInteger forced = 0;
    for (NSString *key in NSUserDefaults.standardUserDefaults.dictionaryRepresentation) {
        forced += [key hasPrefix:SGFlagOverridePrefix];
    }
    atomic_store_explicit(&sg_flagOverrideCount, forced, memory_order_release);
    return forced;
}

static const CGFloat kRowHeight = 56;
static char kRowKey, kInsetKey;

// Fast-path table of collection views with kRowKey attached (raw addresses, never dereferenced),
// so unrelated UICollectionViews skip objc_getAssociatedObject during scrolling.
enum { kAttachedCap = 8 };
static _Atomic(uintptr_t) sg_attached[kAttachedCap];
static _Atomic(int) sg_attachedActive;
static _Atomic(int) sg_attachedOverflow;
static os_unfair_lock sg_attachedLock = OS_UNFAIR_LOCK_INIT;

static inline BOOL isTrackedList(UICollectionView *list) {
    if (atomic_load_explicit(&sg_attachedActive, memory_order_acquire) == 0) return NO;
    if (atomic_load_explicit(&sg_attachedOverflow, memory_order_acquire) > 0) return YES;
    uintptr_t addr = (uintptr_t)list;
    for (NSUInteger i = 0; i < kAttachedCap; i++) {
        if (atomic_load_explicit(&sg_attached[i], memory_order_relaxed) == addr) return YES;
    }
    return NO;
}

// Each part of Spotify on a tile of its own color, as Settings lists its own, so a row is found by its color.
static SGModRow *pageRow(NSString *title, NSString *symbol, UIColor *color, UIViewController *(^page)(void)) {
    return SGWithTile(SGPageRow(title, page), symbol, color);
}

// A page row of the main page as the search sees it: the words it is found by besides its title (SGModRow's
// searchKeywords), and the name the search remembers it as when its results lead there (its searchIdentifier), which
// never changes with the language. A page row has no switch key to be named by, so it is named here.
static SGModRow *foundBy(SGModRow *row, NSString *identifier, NSString *keywords) {
    return SGSearchIdentified(SGSearchKeywords(row, keywords), identifier);
}

// Appearance's and Player's pages are one builder that reads the stored look, so their rows are told apart by the
// keys those rows store under (SGModRow.searchIdentifier falls back to the key). Tab bar, Playlists, Albums and Artists
// open a different page under each look, so their places name the look, and a recent from one look never opens the
// other look's page.
static NSString *namedFor(NSString *name) {
    return [NSString stringWithFormat:@"page.%@", name];
}

static NSString *namedForLook(NSString *name) {
    return [NSString stringWithFormat:@"page.%@.%@", name, SGRedesignedUIStored() ? @"redesigned" : @"native"];
}

static NSString *onOff(BOOL on) {
    return on ? SGL(@"common.on", @"On") : SGL(@"common.off", @"Off");
}

// A look-named row of the main page, remembered in `looked` as (row, name) so the page can name it again when the
// stored look changes under the open page (modSettingsPage's end).
static SGModRow *foundByLook(NSMutableArray<NSArray *> *looked, SGModRow *row, NSString *name, NSString *keywords) {
    [looked addObject:@[row, name]];
    return foundBy(row, namedForLook(name), keywords);
}

// Recents store trails, not just leaf IDs. Replace only the moved prefix; deeper rows keep their IDs.
static NSArray *canonicalPlace(NSArray *place) {
    NSString *root = place.firstObject;
    NSString *child = place.count > 1 ? place[1] : nil;
    BOOL lyrics = [root isEqual:@"page.lyrics.native"] || [root isEqual:@"page.lyrics.redesigned"];
    BOOL player = [root isEqual:@"page.player.native"] || [root isEqual:@"page.player.redesigned"];
    NSArray *prefix = nil;
    if ([root isEqual:@"page.library.redesigned"]) prefix = @[@"page.search.redesigned"];
    else if ((player && [@[SGKeyDJQueue, SGKeyDJQueuePickButton, SGKeyDJQueueSetMode] containsObject:child]) ||
             (([root isEqual:@"page.home.native"] || [root isEqual:@"page.home.redesigned"]) &&
              [@[SGHideHomeDJ, SGRKeyHomeHideDJ, @"ios-home-evopage-impl.idj_show_dj_button", @"ios-home-evopage-impl.dj_mdc_beta_badge_enabled"] containsObject:child]))
        prefix = [root hasSuffix:@".native"] ? @[@"page.dj.native"] : @[@"page.dj.redesigned"];
    else if ([root isEqual:@"page.labs"] && [@[@"ios-playlistcuration-mats.auto_mix_enabled_for_dj", @"ios-playlistcuration-mats.dj_auto_mix_context_menu_enabled"] containsObject:child])
        prefix = @[namedForLook(@"dj")];
    else if (([root isEqual:@"page.albums.redesigned"] || [root isEqual:@"page.playlists.redesigned"]) && [child isEqual:SGRKeyCoverBeside])
        prefix = @[@"page.appearance.redesigned"];
    else if (([root isEqual:@"page.albums.redesigned"] || [root isEqual:@"page.player.redesigned"] || [root isEqual:@"page.lockscreen"]) && [child isEqual:SGKeyMotionLowData])
        prefix = @[@"page.playback"];
    else if ([root isEqual:@"page.lyrics.redesigned"] && [child isEqual:SGKeyLyricsSimplifyTitles]) prefix = @[@"page.player.redesigned"];
    else if (lyrics && [child isEqual:@"page.lyrics.translation"] && place.count == 4 &&
             [@[@"page.lyrics.gemini", @"page.lyrics.claude", @"page.lyrics.openai"] containsObject:place[2]] &&
             [place.lastObject isEqual:SGKeyLyricsTranslationPrompt])
        return @[namedForLook(@"lyrics"), child, place.lastObject];
    else if (lyrics && [child isEqual:@"page.lyrics.translation"] && [place.lastObject isEqual:SGKeyLyricsTranslationPrompt])
        prefix = @[namedForLook(@"lyrics")];
    else if (lyrics && [child isEqual:SGKeyLockScreenLyrics]) prefix = @[@"page.lockscreen"];
    else if (lyrics && [child isEqual:@"page.lyrics.sing"])
        return [@[@"page.sing"] arrayByAddingObjectsFromArray:[place subarrayWithRange:NSMakeRange(2, place.count - 2)]];
    else if ([root isEqual:@"page.mod"] && [child isEqual:SGKeyUpdateBetas]) prefix = @[@"page.mod", @"page.mod.updates"];
    else if ([root isEqual:@"page.mod"] && ([child isEqual:SGKeyShowCacheLimit] || [child isEqual:@"action.spotifyStorage"]))
        prefix = @[@"page.mod", @"page.mod.storage"];
    else if ([root isEqual:@"page.spatialvoice"]) prefix = @[@"page.sing", @"page.spatialvoice"];
    else if ([root isEqual:@"page.ads"] && [child isEqual:SGKeyHideSearchVideos]) prefix = @[@"page.search.native"];
    else if (player && child &&
             [@[@"page.player.blockedartists", @"page.player.blockedsongs", @"page.player.localfiles", @"page.player.losslessaddons", SGKeyLoadAhead, SGKeyLossless] containsObject:child])
        prefix = @[@"page.playback"];
    else if ([root isEqual:@"page.workshop"]) {
        if ([child isEqual:@"page.visualizers"]) prefix = @[@"page.player.redesigned"];
        else if ([child isEqual:@"page.lyricsstyles"]) prefix = @[@"page.lyrics.redesigned"];
        else if ([child isEqual:@"page.freefonts"]) prefix = @[namedForLook(@"appearance"), @"page.font"];
        else if ([child isEqual:@"page.audiopresets"] || [child isEqual:@"page.headphones"]) prefix = @[@"page.audioeffects"];
    }
    return prefix ? [prefix arrayByAddingObjectsFromArray:[place subarrayWithRange:NSMakeRange(1, place.count - 1)]] : place;
}

#if SG_WIREGUARD
// The WireGuard page draws its own table, so the search is given its settings by name; a result opens the page.
@interface SGWGSettingsController (Search) <SGSettingsSearchPages>
@end

@implementation SGWGSettingsController (Search)
- (NSArray<SGModRow *> *)sg_searchPageRows {
    NSArray<NSArray<NSString *> *> *named = @[
        @[SGL(@"settings.wireguard.enable", @"Use this connection in the app"), @"wireguard.enable"],
        @[SGL(@"settings.wireguard.section_server", @"Proxy server"), @"wireguard.server"],
        @[SGL(@"settings.wireguard.import_file", @"Import .conf file"), @"wireguard.profile"],
        @[SGL(@"settings.wireguard.lyrics", @"Lyrics requests"), @"wireguard.lyrics"],
        @[SGL(@"settings.wireguard.check_country", @"Check country and exit IP"), @"wireguard.country"],
        @[SGL(@"settings.wireguard.check_copy", @"Copy diagnostics"), @"wireguard.diagnostics"],
    ];
    NSMutableArray<SGModRow *> *rows = [NSMutableArray array];
    for (NSArray<NSString *> *entry in named) {
        SGModRow *row = [SGModRow new];
        row.title = entry[0];
        [rows addObject:SGSearchIdentified(row, entry[1])];
    }
    return rows;
}
@end
#endif

static UIViewController *modSettingsPage(void) {
    // Opening the page is the only thing that asks; the cache keeps it to once every six hours.
    SGCheckForUpdate(NO);
    NSMutableArray<SGModSection *> *sections = [NSMutableArray array];
    NSMutableArray<NSArray *> *looked = [NSMutableArray array];
    // A build the lock screen cannot open leads the page, above the tweaks: it is the one thing here
    // that no switch can put right, and it is worth reading before anything else.
    SGModRow *signing = SGSigningWarningRow();
    NSMutableArray<SGModRow *> *warnings = [NSMutableArray arrayWithArray:SGEnvironmentWarningRows()];
    if (signing) [warnings insertObject:signing atIndex:0];
    // A free Apple ID's week runs out with no warning from iOS, so its date waits here too, not only under Mod.
    if (SGSigningWeekLong()) [warnings addObject:SGWithSymbol(SGSigningExpiryRow(), @"clock.badge.exclamationmark")];
    if (warnings.count) [sections addObject:SGSection(nil, warnings)];

    // The tile colors are the system palette's, in dark mode except where SGColorRGB gives a lighter or deeper shade.
    [sections addObject:SGNotedSection(SGL(@"settings.main.look.header", @"Look & navigation"), @[
        SGRedesignedUIRow(),
        foundByLook(looked, pageRow(SGL(@"settings.main.appearance.title", @"Appearance"), @"paintpalette.fill", UIColor.systemPurpleColor, ^UIViewController *{ return SGAppearancePage(); }),
                @"appearance",
                SGL(@"settings.search.appearance.keywords", @"theme colour color typeface font amoled black dark icon")),
        foundByLook(looked, pageRow(SGL(@"settings.main.tabbar.title", @"Tab bar"), @"rectangle.bottomthird.inset.filled", UIColor.systemGrayColor, ^UIViewController *{ return SGNavbarPage(); }),
                @"tabbar",
                SGBelowiOS26() && SGRedesignedUIStored() ?
                    [SGL(@"settings.search.tabbar.keywords", @"navigation bar tabs bottom") stringByAppendingFormat:@" %@", SGL(@"settings.tabbar.lens_accent.title", @"Tabs in the accent")] :
                    SGL(@"settings.search.tabbar.keywords", @"navigation bar tabs bottom")),
    ], SGRestartNote)];

    // Each row opens the screen settings of the look currently selected.
    SGModRow *playlists = foundByLook(looked, pageRow(SGL(@"settings.home.playlists.row.title", @"Playlists"), @"music.note.list", UIColor.systemBlueColor, ^UIViewController *{ return SGRedesignedUIStored() ? SGRPlaylistSettingsPage() : SGPlaylistSettingsPage(); }),
                                  @"playlists",
                                  SGL(@"settings.search.playlists.keywords", @"playlist page album cover"));
    SGModRow *search = foundByLook(looked, pageRow(SGL(@"settings.main.search_library.title", @"Search & Library"), @"magnifyingglass", UIColor.systemYellowColor, ^UIViewController *{ return SGSearchLibrarySettingsPage(); }),
                               @"search",
                               SGL(@"settings.search.search_library.keywords", @"browse categories chips sort grid compact carousel"));
    SGWithNew(search, @"searchPage");
#if SG_CLOVER
    NSString *cloverTitle = SGL(@"clover.settings.title", @"Clover");
    SGModRow *clover = foundBy(pageRow(cloverTitle, SGCloverSymbol, UIColor.systemGreenColor, ^UIViewController *{
        SGModPage *page = [[SGModPage alloc] initWithTitle:cloverTitle intro:nil sections:SGShaderPortSections() footer:nil];
        page.tiles = YES;
        return page;
    }), namedFor(@"clover"), SGL(@"clover.settings.search", @"shaders Metal WGSL player lyrics lock screen"));
    clover.tileImage = SGCloverTile();
    clover.value = ^{ return SGShaderPortOn() ? SGL(@"common.on", @"On") : SGL(@"common.off", @"Off"); };
#endif
    SGModRow *albums = foundByLook(looked, pageRow(SGL(@"settings.main.albums.title", @"Albums"), @"square.stack.fill", SGColorRGB(0x34C759), ^UIViewController *{ return SGRedesignedUIStored() ? SGRAlbumSettingsPage() : SGAlbumSettingsPage(); }),
                               @"albums",
                               SGL(@"settings.search.albums.keywords", @"album cover notes credits"));
    SGModRow *artists = foundByLook(looked, pageRow(SGL(@"settings.main.artists.title", @"Artists"), @"music.mic", SGColorRGB(0x30B0C7), ^UIViewController *{ return SGRedesignedUIStored() ? SGRArtistSettingsPage() : SGArtistSettingsPage(); }),
                                @"artists",
                                SGL(@"settings.search.artists.keywords", @"artist header photo bio"));
    SGModRow *home = foundByLook(looked, pageRow(SGL(@"settings.main.home.title", @"Home"), @"house.fill", UIColor.systemBrownColor, ^UIViewController *{ return SGRedesignedUIStored() ? SGRHomeSettingsPage() : SGHomeSettingsPage(); }),
                                       @"home",
                                       SGL(@"settings.search.home.keywords", @"home page gradient"));
    [sections addObject:SGSection(SGL(@"settings.main.screens.header", @"Screens"), @[
        home, search,
        foundByLook(looked, pageRow(SGL(@"settings.main.player.title", @"Player"), @"play.fill", UIColor.systemPinkColor, ^UIViewController *{ return SGPlayerSettingsPage(); }),
                @"player",
                SGL(@"settings.search.player.keywords", @"now playing shuffle repeat gestures queue")),
        foundByLook(looked, pageRow(SGL(@"settings.main.lyrics.title", @"Lyrics"), @"quote.bubble.fill", UIColor.systemOrangeColor, ^UIViewController *{ return SGLyricsSettingsPage(); }),
                @"lyrics",
                SGL(@"settings.search.lyrics.keywords", @"karaoke translation romanization furigana sync delay")),
#if SG_CLOVER
        clover,
#endif
        albums,
        artists,
        playlists,
    ])];

    // Sing and the audio effects work on the sound, so both looks have them; Audio effects says how many are on.
    SGModRow *sing = foundBy(pageRow(SGL(@"settings.main.sing.title", @"Karaoke"), @"mic.fill", SGColorRGB(0x8C42B3), ^UIViewController *{ return SGSingSettingsPage(); }),
                             namedFor(@"sing"),
                             SGL(@"settings.search.sing.keywords", @"sing karaoke vocals voice remove spatial headphones"));
    sing.value = ^NSString *{ return SGSingSummary(); };
    SGModRow *audioEffects = foundBy(pageRow(SGL(@"settings.main.audio_effects.title", @"Audio effects"), @"slider.vertical.3", UIColor.systemRedColor, ^UIViewController *{ return SGDSPSettingsPage(); }),
                                     namedFor(@"audioeffects"),
                                     SGL(@"settings.search.audio_effects.keywords", @"equalizer eq bass treble crossfeed reverb compressor limiter"));
    audioEffects.value = ^NSString *{ return SGDSPSummary(); };
    // AutoMix sets Spotify's own Automix and Crossfade, which its player does under either look.
    SGModRow *autoMix = foundBy(pageRow(SGL(@"settings.main.automix.title", @"AutoMix"), @"arrow.triangle.merge", SGColorRGB(0xF05D6C), ^UIViewController *{ return SGAutoMixSettingsPage(); }),
                                namedFor(@"automix"),
                                SGL(@"settings.search.automix.keywords", @"automix crossfade gapless transition mix"));
    autoMix.value = ^NSString *{ return SGAutoMixSummary(); };
    SGModRow *playback = foundBy(pageRow(SGL(@"settings.playback.title", @"Playback & local files"), @"play.square.stack.fill", UIColor.systemIndigoColor,
        ^UIViewController *{ return SGPlaybackSettingsPage(); }), namedFor(@"playback"),
        SGL(@"settings.search.playback.keywords", @"sleep timer blocked artists songs lossless import load ahead prefetch"));
    playback.value = ^NSString *{
        if (SGFlag(SGKeyLossless, NO)) return SGL(@"settings.lossless.files.title", @"Lossless files");
        if (SGFlag(SGKeyArtistBlock, NO)) return SGL(@"settings.player.blocked_artists.title", @"Blocked artists");
        if (SGEnabled(SGKeyLoadAhead)) return SGL(@"settings.load_ahead.title", @"Load ahead");
        return nil; // No master switch: a timer or blocked song can still be in effect.
    };
    SGModRow *stats = foundBy(pageRow(SGL(@"settings.main.listening_stats.title", @"Listening stats"), @"chart.bar.fill", UIColor.systemBlueColor, ^UIViewController *{ return SGListeningStatsPage(); }),
        namedFor(@"listeningstats"), SGL(@"settings.search.listening_stats.keywords", @"statistics history top songs streaks charts"));
    stats.value = ^NSString *{ return SGListeningStatsSummary(); };
    [sections addObject:SGSection(SGL(@"settings.main.audio.header", @"Audio & playback"), @[audioEffects, sing, autoMix, playback, stats])];

    SGModRow *lock = foundBy(pageRow(SGL(@"settings.main.lock_screen.title", @"Lock screen"), @"lock.iphone", SGColorRGB(0x32ADE6), ^UIViewController *{ return SGLockScreenWidgetPage(); }),
        namedFor(@"lockscreen"), SGL(@"settings.search.lock_screen.keywords", @"lock screen wallpaper moving artwork lyrics widget"));
    lock.value = ^NSString *{
        switch (SGLockScreenArtwork()) {
            case SGLockArtworkMotion: return SGL(@"settings.lockscreen.artwork.choice.moving", @"Moving artwork");
            case SGLockArtworkEverySong: return SGL(@"settings.lockscreen.artwork.choice.every_song", @"Every song");
            case SGLockArtworkMotionLyrics: return SGL(@"settings.lockscreen.artwork.choice.moving_with_lyrics", @"Moving artwork with lyrics");
            case SGLockArtworkLyrics: return SGL(@"settings.main.lyrics.title", @"Lyrics");
            default: return SGFlag(SGKeyLockScreenLyrics, NO) ? SGL(@"settings.main.lyrics.title", @"Lyrics") : onOff(NO);
        }
    };
    NSMutableArray *outside = [NSMutableArray arrayWithObject:lock];
    // The Live Activity works under both looks, where ActivityKit's card does.
    if (@available(iOS 17.0, *)) {
        SGModRow *liveActivity = foundBy(pageRow(SGL(@"settings.main.live_activity.title", @"Live Activity"), @"iphone", UIColor.systemOrangeColor, ^UIViewController *{ return SGLiveActivitySettingsPage(); }),
                                         namedFor(@"liveactivity"),
                                         SGL(@"settings.search.live_activity.keywords", @"dynamic island lock screen apple watch carplay card activity"));
        liveActivity.value = ^NSString *{ return SGLiveActivitySummary(); };
        [outside addObject:liveActivity];
    }
    SGModRow *pip = SGWithTile(SGLyricsPiPRow(), @"pip", UIColor.systemIndigoColor);
    pip.title = SGL(@"settings.main.pip.title", @"Picture in Picture");
    foundBy(pip, namedFor(@"lyricspip"), SGL(@"settings.search.pip.keywords", @"PiP floating lyrics video"));
    pip.value = ^NSString *{ return onOff(SGFlag(SGKeyLyricsPiP, NO)); };
    SGModRow *airpods = foundBy(pageRow(SGL(@"settings.main.airpods_gestures.title", @"AirPods gestures"), @"airpods", UIColor.systemCyanColor, ^UIViewController *{ return SGHeadGesturesSettingsPage(); }),
                namedFor(@"airpods"),
                SGL(@"settings.search.airpods.keywords", @"head gestures nod shake headphones airpods"));
    airpods.value = ^NSString *{ return onOff(SGFlag(SGKeyHeadGestures, NO)); };
    SGModRow *vibrations = foundBy(pageRow(SGL(@"settings.main.vibrations.title", @"Vibrations"), @"waveform", UIColor.systemGreenColor, ^UIViewController *{ return SGVibrationsSettingsPage(); }),
        namedFor(@"vibrations"), SGL(@"settings.search.vibrations.keywords", @"haptics vibration haptic feedback buzz"));
    vibrations.value = ^NSString *{
        BOOL controls = SGEnabled(SGKeyControlHaptics);
        if (SGMusicHapticsOn() || SGMusicHapticsInBackground())
            return controls ? SGL(@"settings.vibrations.both", @"Controls & music") : SGL(@"settings.vibrations.music.title", @"Music Haptics");
        return controls ? SGL(@"settings.vibrations.controls.title", @"Controls") : onOff(NO);
    };
    [outside addObjectsFromArray:@[pip, airpods, vibrations]];
    [sections addObject:SGSection(SGL(@"settings.main.outside.header", @"Outside Spotify & devices"), outside)];
    NSMutableArray *privacy = [NSMutableArray arrayWithObject:
        foundBy(pageRow(SGL(@"settings.main.premium_ads_privacy.title", @"Premium, ads & privacy"), @"hand.raised.fill", UIColor.systemBlueColor, ^UIViewController *{ return SGAdsSettingsPage(); }),
                namedFor(@"ads"), SGL(@"settings.search.premium_ads_privacy.keywords", @"ads adverts block telemetry tracking privacy sponsors"))];
#if SG_WIREGUARD
    SGModRow *wireguard = foundBy(pageRow(SGL(@"settings.main.wireguard.title", @"WireGuard & proxy"), @"network", UIColor.systemTealColor,
                               ^UIViewController *{ return [SGWGSettingsController new]; }), @"wireguard",
                               SGL(@"settings.search.wireguard.keywords", @"lyrics requests Genius direct blocked sources tunnel proxy VPN"));
    wireguard.value = ^NSString *{
        switch (SGWGCurrentState()) {
            case SGWGStateOff: return onOff(NO);
            case SGWGStateRunning: return SGWGReady()
                ? SGL(@"settings.wireguard.state_running", @"Engine started")
                : SGL(@"settings.main.proxy.blocked", @"Blocked");
            case SGWGStateExternalProxy: return SGWGReady()
                ? SGL(@"settings.main.proxy.applied", @"Proxy applied")
                : SGL(@"settings.main.proxy.blocked", @"Blocked");
            case SGWGStateStarting: return SGL(@"settings.wireguard.state_starting", @"Starting");
            case SGWGStatePaused: return SGL(@"settings.main.proxy.paused", @"Paused (offline)");
            case SGWGStateWaitingProfile: return SGL(@"settings.main.proxy.waiting", @"Waiting for unlock");
            case SGWGStateUnsupported: return SGL(@"settings.karaoke.status.unavailable", @"Unavailable");
            default: return SGL(@"settings.main.proxy.blocked", @"Blocked");
        }
    };
    [privacy addObject:wireguard];
#endif
    [sections addObject:SGSection(SGL(@"settings.main.privacy.header", @"Privacy, network & downloads"), privacy)];

    SGModRow *mod = foundBy(pageRow(SGL(@"settings.main.mod.title", @"Mod"), @"info.circle", SGColorRGB(0x7D7D81), ^UIViewController *{ return SGAboutPage(); }),
                            namedFor(@"mod"),
                            SGL(@"settings.search.mod.keywords", @"about version update export import backup diagnostics"));
    mod.value = ^NSString *{ return @(SG_VERSION); };
    SGModRow *flags = foundBy(pageRow(SGL(@"settings.main.all_flags.title", @"All flags"), @"flag.fill", UIColor.systemOrangeColor, ^UIViewController *{ return SGAllFlagsPage(); }),
                              namedFor(@"allflags"),
                              SGL(@"settings.search.all_flags.keywords", @"remote config feature flags overrides"));
    flags.value = ^NSString *{
        NSUInteger forced = cachedFlagOverrideCount();
        return forced ? @(forced).stringValue : nil;
    };
    [sections addObject:SGSection(SGL(@"settings.main.advanced.header", @"Advanced & about"), @[
            foundBy(pageRow(SGL(@"settings.main.labs.title", @"Labs"), @"testtube.2", UIColor.systemGreenColor, ^UIViewController *{ return SGLabsPage(); }),
                    namedFor(@"labs"),
                    SGL(@"settings.search.labs.keywords", @"experimental experiments flags")),
            foundByLook(looked, pageRow(SGL(@"settings.dj.section", @"DJ"), @"music.mic", SGColorRGB(0x4857D9), ^UIViewController *{ return SGDJSettingsPage(); }),
                        @"dj", SGL(@"settings.search.dj.keywords", @"AI DJ queue next set home card button beta badge auto mix")),
            flags,
            mod,
    ])];
    SGModPage *page = [[SGModPage alloc] initWithTitle:@"Retrine" intro:nil sections:sections footer:nil];
    page.tiles = YES;
    page.searchable = YES;
    // Read once, as the rows are: a switch flipped while the page is open does not move it.
    page.searchStartsHidden = SGRedesignedUIStored();
    SGSettingsIndexMovesWith(page, ^NSArray *(NSArray *place) { return canonicalPlace(place); });
    // The page can stay open as Redesigned UI is flipped and the root is not rebuilt (the restart can be put off), so
    // the search names these rows again whenever it reads the page, with the page each of them opens.
    SGSettingsIndexRenamesWith(page, ^{
        for (NSArray *entry in looked) ((SGModRow *)entry[0]).searchIdentifier = namedForLook(entry[1]);
    });
    return page;
}

#pragma mark - row in the settings list and the side drawer

// The last row of Spotify's settings list, chevron and all, or the first of the side drawer's,
// drawn like the drawer's own rows: no chevron, icon and title 4pt further in.
@interface SGModSettingsRow : UIControl
@property (nonatomic) BOOL drawer;
- (void)trackForList:(UICollectionView *)list;
- (void)untrack;
@end

@implementation SGModSettingsRow {
    UIImageView *_icon;
    UILabel *_title;
    UIImageView *_chevron;
    int _trackSlot;
    BOOL _tracked;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _trackSlot = -1;
    _icon = SGSymbolView(@"slider.horizontal.3", 20, UIImageSymbolWeightRegular, 24);
    _title = [UILabel new];
    _title.text = SGL(@"settings.main.entry.title", @"Mod Settings");
    _title.textColor = UIColor.whiteColor;
    _chevron = SGSymbolView(@"chevron.right", 11, UIImageSymbolWeightSemibold, 12);
    for (UIView *v in @[_icon, _title, _chevron]) [self addSubview:v];
    [self addTarget:self action:@selector(open) forControlEvents:UIControlEventTouchUpInside];
    return self;
}

- (void)trackForList:(UICollectionView *)list {
    if (!list) return;
    uintptr_t addr = (uintptr_t)list;
    os_unfair_lock_lock(&sg_attachedLock);
    if (_tracked) {
        os_unfair_lock_unlock(&sg_attachedLock);
        return;
    }
    int slot = -1;
    for (NSUInteger i = 0; i < kAttachedCap; i++) {
        if (atomic_load_explicit(&sg_attached[i], memory_order_relaxed) == 0) {
            atomic_store_explicit(&sg_attached[i], addr, memory_order_release);
            slot = (int)i;
            break;
        }
    }
    if (slot < 0) atomic_fetch_add_explicit(&sg_attachedOverflow, 1, memory_order_release);
    atomic_fetch_add_explicit(&sg_attachedActive, 1, memory_order_release);
    _trackSlot = slot;
    _tracked = YES;
    os_unfair_lock_unlock(&sg_attachedLock);
}

- (void)untrack {
    os_unfair_lock_lock(&sg_attachedLock);
    if (!_tracked) {
        os_unfair_lock_unlock(&sg_attachedLock);
        return;
    }
    _tracked = NO;
    int slot = _trackSlot;
    _trackSlot = -1;
    if (slot >= 0) atomic_store_explicit(&sg_attached[slot], 0, memory_order_release);
    else atomic_fetch_sub_explicit(&sg_attachedOverflow, 1, memory_order_release);
    atomic_fetch_sub_explicit(&sg_attachedActive, 1, memory_order_release);
    os_unfair_lock_unlock(&sg_attachedLock);
}

- (void)dealloc {
    [self untrack];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _title.font = SGSpotifyListFont();
    CGFloat width = self.bounds.size.width, height = self.bounds.size.height, lead = self.drawer ? 4 : 0;
    _icon.frame = CGRectMake(12 + lead, (height - 24) / 2, 24, 24);
    _title.frame = CGRectMake(48 + lead, 0, width - 96, height);
    _chevron.frame = CGRectMake(width - 24, (height - 12) / 2, 12, 12);
    _chevron.hidden = self.drawer;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.5 : 1;
}

static UIViewController *settingsListIn(UIViewController *page, Class kind) {
    if ([page isKindOfClass:kind]) return page;
    for (UIViewController *child in page.childViewControllers) {
        UIViewController *found = settingsListIn(child, kind);
        if (found) return found;
    }
    return nil;
}

// The drawer is presented over the app, so its row closes it first and pushes onto the stack it
// was covering, the way the drawer's own rows open their pages.
- (void)open {
    UIViewController *owner = nil;
    for (UIResponder *r = self; r && !owner; r = r.nextResponder) {
        if ([r isKindOfClass:UIViewController.class]) owner = (UIViewController *)r;
    }
    UIViewController *presenting = self.drawer ? owner.presentingViewController : nil;
    if (!presenting) {
        SGShowPage(owner, modSettingsPage());
        return;
    }
    [presenting dismissViewControllerAnimated:YES completion:^{
        UINavigationController *nav = (UINavigationController *)settingsListIn(presenting, UINavigationController.class);
        SGShowPage(nav.topViewController ?: presenting, modSettingsPage());
    }];
}

@end

// The tab bar's controller holds no stack itself; the selected tab's sits among its parent's children.
void SGOpenModSettings(UIView *source) {
    UIViewController *owner = nil;
    for (UIResponder *r = source; r && !owner; r = r.nextResponder) {
        if ([r isKindOfClass:UIViewController.class]) owner = (UIViewController *)r;
    }
    UINavigationController *nav = nil;
    for (UIViewController *page = owner; page && !nav; page = page.parentViewController)
        nav = (UINavigationController *)settingsListIn(page, UINavigationController.class);
    SGShowPage(nav.topViewController ?: SGTopController(), modSettingsPage());
}

// At the end of the settings list, or above the first row of the drawer's, with the inset for it
// added again whenever Spotify resets the inset.
static void placeRow(UICollectionView *list, SGModSettingsRow *row) {
    SGAdoptFonts(list, row);
    CGFloat bottom = list.contentSize.height;
    row.hidden = !row.drawer && bottom <= 0;
    row.frame = CGRectMake(0, row.drawer ? -kRowHeight : bottom, list.bounds.size.width, kRowHeight);

    UIEdgeInsets inset = list.contentInset;
    NSValue *applied = objc_getAssociatedObject(list, &kInsetKey);
    if (applied && UIEdgeInsetsEqualToEdgeInsets(inset, applied.UIEdgeInsetsValue)) return;
    if (row.drawer) inset.top += kRowHeight;
    else inset.bottom += kRowHeight;
    objc_setAssociatedObject(list, &kInsetKey, [NSValue valueWithUIEdgeInsets:inset], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    list.contentInset = inset;
}

// Media quality, Playback, Account and most of the rest of settings are the same controller class
// as the list they were opened from, which is why the row turned up at the end of all of them.
// What is on the navigation stack is not that controller though: every page in the app is wrapped
// in a MusicAppPageHostingViewController (trees/settings notifications opened.txt), and Spotify
// pushes a settings sub page as a page of its own, leaving the list it came from on the stack
// underneath. So the settings list inside the lowest wrapper that holds one is the list the row
// belongs at the end of, and a controller with no stack to be found on keeps the row rather than
// losing it.
static BOOL isSettingsRoot(UIViewController *list) {
    for (UIViewController *page in list.navigationController.viewControllers) {
        UIViewController *found = settingsListIn(page, list.class);
        if (found) return found == list;
    }
    return YES;
}

%hook _TtC21Settings_PlatformImpl26SettingsListViewController
- (void)viewDidLayoutSubviews {
    %orig;
    BOOL root = isSettingsRoot((UIViewController *)self);
    for (UIView *sub in ((UIViewController *)self).view.subviews) {
        if (![sub isKindOfClass:UICollectionView.class]) continue;
        SGModSettingsRow *row = objc_getAssociatedObject(sub, &kRowKey);
        // A page that laid itself out before it was on the stack looked like the list for as long
        // as that took; the row goes again as soon as it can be seen for what it is.
        if (!root) {
            [row untrack];
            [row removeFromSuperview];
            objc_setAssociatedObject(sub, &kRowKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            continue;
        }
        if (row) continue;
        row = [[SGModSettingsRow alloc] initWithFrame:CGRectZero];
        [row trackForList:(UICollectionView *)sub];
        objc_setAssociatedObject(sub, &kRowKey, row, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [sub addSubview:row];
    }
}
%end

// The drawer's list (trees/test6.txt: SideDrawerListCollectionView under the profile header, Your
// plan its first cell) is one of several collection views on the page, so it is found by name, and
// its class is kept for the list's own layout below to know it by. Spotify 9.1.90 and 9.2.0 both
// hold two classes of that name (hashes 1D8CA7A9… and EC26843C…) and the drawer shows EC26843C…,
// which is looked up at launch so the list gets its row on its first layout, even before its
// controller's; the controller still records whichever one it holds.
static Class sg_drawerList;

// Spotify can take the list's subviews away and fill it again while keeping the list itself, so a
// row that has lost its place is put back rather than a second one made.
static void attachDrawerRow(UICollectionView *list) {
    SGModSettingsRow *row = objc_getAssociatedObject(list, &kRowKey);
    if (!row) {
        row = [[SGModSettingsRow alloc] initWithFrame:CGRectZero];
        row.drawer = YES;
        [row trackForList:list];
        objc_setAssociatedObject(list, &kRowKey, row, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (row.superview != list) [list addSubview:row];
}

%hook _TtC23SideDrawer_ListPageImpl18ListViewController
- (void)viewDidLayoutSubviews {
    %orig;
    SGForEachView(((UIViewController *)self).view, ^(UIView *v) {
        if (![v isKindOfClass:UICollectionView.class] || !SGClassNamed(v.class, @"SideDrawerListCollectionView")) return;
        sg_drawerList = v.class;
        attachDrawerRow((UICollectionView *)v);
    });
}
%end

// The lists lay out after their controllers and again whenever their content changes. The drawer's
// can fill after its controller laid out, so its row is made or put back there too. Either list's row
// that Spotify took away with the list's subviews is put back before it is placed.
%hook UICollectionView
- (void)layoutSubviews {
    %orig;
    BOOL drawer = sg_drawerList && [self isKindOfClass:sg_drawerList];
    if (!drawer && !isTrackedList(self)) return;
    if (drawer) attachDrawerRow(self);
    SGModSettingsRow *row = objc_getAssociatedObject(self, &kRowKey);
    if (!row) return;
    if (row.superview != self) [self addSubview:row];
    placeRow(self, row);
}
%end

%ctor {
    SGWarmSigningProfile();
    sg_drawerList = SGFileprivateViewClass("_TtC23SideDrawer_ListPageImplP33_EC26843CE7F7B34D401C435D0D00839328SideDrawerListCollectionView", UICollectionView.class);
    %init;
    SGRequireClasses(@[@"_TtC21Settings_PlatformImpl26SettingsListViewController", @"_TtC23SideDrawer_ListPageImpl18ListViewController"]);
    SGRegisterPages();
    SGCheckSigningOnce();
    SGWatchForUpdates();
}
