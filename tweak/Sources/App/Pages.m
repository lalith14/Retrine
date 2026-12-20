#import "Core/SGCore.h"
#import "Shared/AppBackground/SGAppBackgroundSettings.h"
#import "Core/SGOptionalWork.h"
#import "Shared/AnimatedArtwork/AnimatedArtwork.h"
#import "Shared/ArtworkManager/SGArtworkItems.h"
#import "Redesigned/ArtworkStudio/SGRArtworkStudio.h"
#import "Shared/AppIcon/AppIcon.h"
#import "Shared/Fonts/Fonts.h"
#import "Shared/PlanLabel/PlanLabel.h"
#import "Shared/LyricsTranslation/LyricsTranslation.h"
#import "Redesigned/Player/Player.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "Pages.h"
#import "Shared/ArtistBlock/ArtistBlock.h"
#import "Shared/Gestures/Gestures.h"
#import "Shared/Lyrics/Lyrics.h"
#import "Shared/LyricsMeanings/Meanings.h"
#import "Shared/Player/PlayerSettings.h"
#import "Shared/Player/QueueToast.h"
#import "Shared/Player/SongMenu.h"
#import "Shared/Player/AudioQuality.h"
#import "Shared/Player/SpeedPitch.h"
#import "Shared/Sing/Sing.h"
#import "Native/Appearance/Appearance.h"
#import "Native/Navbar/Navbar.h"
#import "Native/NowPlayingBar/NowPlayingBar.h"
#import "Native/Player/NowPlaying.h"
#import "Shared/LiveActivity/LiveActivity.h"
#import "Shared/Lossless/SGLossless.h"
#import "Shared/LosslessAddons/SGLosslessAddons.h"
#import "Shared/LocalFiles/LocalAudioImport.h"
#import "Redesigned/Lyrics/LyricsText.h"
#import "Redesigned/Lyrics/LyricsLook.h"
#import "Redesigned/Lyrics/LyricsTools.h"
#import "Redesigned/Lyrics/AutoTranslation.h"
#import "Redesigned/Navbar/Navbar.h"
#import "Redesigned/NowPlayingBar/NowPlayingBar.h"
#import "Redesigned/Kit/SGRAccent.h"
#import "Redesigned/Kit/SGRPagePreview.h"
#import "Redesigned/Search/Search.h"
#import "Redesigned/Library/Library.h"
#import "Native/Home/Home.h"
#import "Redesigned/Home/Home.h"
#import "Shared/Flags/Flags.h"
#import "Shared/AdBlock/AdBlock.h"

NSString *SGRedesignedUIInfoText(void) {
    return SGL(@"settings.redesign.info", @"Redesigned uses Retrine's Apple Music-inspired interface. Native keeps Spotify's interface. Appearance settings are separate for each look; shared features work in both. Switching requires a restart.");
}

// Below iOS 26 the redesign also needs SGKeyRedesignUntested (Core/SGUIMode.h): whoever calls this has
// shown the warning. Turning it off takes that back, so turning it on again warns again.
void SGSetRedesignedUI(BOOL on) {
    SGSetEnabled(SGKeyRedesign, on);
    SGSetEnabled(SGKeyRedesignUntested, on && !SGRedesignAvailable());
}

NSString *SGRedesignUntestedWarning(void) {
    return [NSString stringWithFormat:SGL(@"settings.redesign.untested.alert.message", @"On iOS %@ the redesign uses a dark blur. On supported devices you can try Legacy Liquid Glass in Appearance. The redesign is untested here: pages may not fit, and Spotify may freeze at startup. If it cannot start, the next launch goes back to Native."),
            UIDevice.currentDevice.systemVersion];
}

// The whole look changes hands at launch, so the switch asks for the restart straight away rather than
// leaving Spotify half in the old look.
static void offerRestart(BOOL on) {
    SGOfferRestart(on ? SGL(@"settings.redesign.restart_on.alert.message", @"The redesign takes over when Spotify starts again. Spotify closes now; open it again to see it.") : SGL(@"settings.redesign.restart_off.alert.message", @"Spotify's own look comes back when Spotify starts again. Spotify closes now; open it again to see it."));
}

// Below iOS 26 the switch stores the warning's key, not the look's: it is on only once the warning has
// been accepted, which restarts Spotify at once, so the switch never reads on for a look that is not coming.
static SGModRow *untestedRow(void) {
    SGModRow *row = SGOptionRow(SGL(@"settings.redesign.title", @"Redesigned UI"), [NSString stringWithFormat:SGL(@"settings.redesign.untested.subtitle", @"Untested on iOS %@"), UIDevice.currentDevice.systemVersion], SGKeyRedesignUntested);
    row.glows = YES;
    row.info = SGRedesignedUIInfo;
    row.changed = ^(BOOL on) {
        if (!on) {
            SGSetRedesignedUI(NO);
            offerRestart(NO);
            return;
        }
        SGSetEnabled(SGKeyRedesignUntested, NO);   // the page reloads to off; the warning's button turns it on
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:SGL(@"settings.redesign.confirm.alert.title", @"Turn on the redesign?")
            message:[SGRedesignUntestedWarning() stringByAppendingString:SGL(@"settings.redesign.confirm_restart.alert.message", @"\n\nSpotify restarts to turn it on.")]
            preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:SGL(@"common.cancel", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:SGL(@"settings.redesign.action.turn_on_and_restart", @"Turn On and Restart") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            SGSetRedesignedUI(YES);
            SGRestartSpotify();
        }]];
        SGPresentDark(alert);
        [SGTopController() presentViewController:alert animated:YES completion:nil];
    };
    return SGWithTile(row, @"sparkles", UIColor.systemIndigoColor);
}

SGModRow *SGRedesignedUIRow(void) {
    if (!SGRedesignAvailable()) return untestedRow();
    SGModRow *redesign = SGOptionRow(SGL(@"settings.redesign.title", @"Redesigned UI"), nil, SGKeyRedesign);
    redesign.glows = YES;
    redesign.info = SGRedesignedUIInfo;
    redesign.changed = ^(BOOL on) {
        SGSetRedesignedUI(on);
        offerRestart(on);
    };
    return SGWithTile(redesign, @"sparkles", UIColor.systemIndigoColor);
}

// The words the search finds these rows by besides their titles (SGModRow.searchKeywords): what the settings are
// called elsewhere, and what people call what they change, in this language.
static void foundBy(NSArray<SGModRow *> *rows, NSString *keywords) {
    for (SGModRow *row in rows) {
        NSString *specific = row.searchKeywords;
        SGSearchKeywords(row, specific.length ? [NSString stringWithFormat:@"%@\n%@", specific, keywords] : keywords);
    }
}

// The name the search remembers a page row of these pages as when its results lead there (SGModRow.searchIdentifier):
// a page row has no key to be named by, and the name must not be its title, which the language changes. Pages whose
// rows differ by look are under a look-named row already, or say the look here.
static SGModRow *named(SGModRow *row, NSString *name) {
    return SGSearchIdentified(row, [NSString stringWithFormat:@"page.%@", name]);
}

// The stored look's own rows, then the font and the app icon, which work under either look on any iOS.
// Redesigned UI itself leads Mod Settings' main page.
//
// A row is remembered by the search under its own key (SGModRow.searchIdentifier falls back to it), which is already
// the look's: the native look's Accent color rows store under SGKeyAccent and SGKeyAmoled, the redesign's under
// SGRKeyAccent and SGRKeyAccentAuto, so one recent place can never lead into the other look's setting. The rows of
// either look's list that have no key of their own (the accent preset and color rows, whose keys their blocks hold)
// carry a searchIdentifier set where they are built.
UIViewController *SGAppearancePage(void) {
    NSMutableArray<SGModRow *> *everywhere = [NSMutableArray arrayWithArray:SGAppFontRows()];
    SGModRow *icon = SGAppIconRow();
    if (icon) [everywhere addObject:icon];
    NSMutableArray *sections = [(SGRedesignedUIStored() ? SGRAppearanceSections() : SGNativeAppearanceSections()) mutableCopy];
    for (SGModSection *section in sections)
        foundBy(section.rows, SGL(@"settings.search.appearance.look.keywords", @"theme colour color accent typeface amoled black dark"));
    [sections insertObject:SGSection(nil, @[SGAppBackgroundRow()]) atIndex:0];
    NSString *menus = SGL(@"menu.section", @"Menus");
    SGModRow *album = SGOptionRow(SGL(@"menu.song_album.title", @"Album in song menus"),
        SGL(@"menu.song_album.subtitle", @"Show the album name next to the artist in a song’s More menu"), SGKeySongMenuAlbum);
    SGSearchKeywords(album, SGL(@"menu.song_album.keywords", @"track context menu subtitle playlist player"));
    SGWithSymbol(album, @"opticaldisc");
    SGModSection *menuSection = nil;
    for (SGModSection *section in sections) {
        if ([section.title isEqualToString:menus]) menuSection = section;
    }
    if (menuSection) menuSection.rows = [menuSection.rows arrayByAddingObject:album];
    else [sections addObject:SGSection(menus, @[album])];
    NSString *pagesHeader = SGL(@"settings.appearance.pages.header", @"Pages & badges");
    SGModRow *planLabel = SGPlanLabelRow();
    SGModSection *pagesSection = nil;
    for (SGModSection *section in sections) {
        if ([section.title isEqualToString:pagesHeader]) {
            pagesSection = section;
            break;
        }
    }
    if (pagesSection) {
        pagesSection.rows = [pagesSection.rows arrayByAddingObject:planLabel];
    } else {
        [sections addObject:SGSection(pagesHeader, @[planLabel])];
    }
    foundBy(everywhere, SGL(@"settings.search.appearance.everywhere.keywords", @"typeface font app icon"));
    [sections addObject:SGSection(SGL(@"settings.appearance.font_icon.header", @"Font & app icon"), everywhere)];
    SGModRow *studio = named(SGPageRow(SGL(@"studio.title", @"Cover & Logo Studio"), ^UIViewController *{
        return SGRArtworkManager();
    }), @"appearance.artworkStudio");
    studio.value = ^NSString *{ return SGArtworkCount(); };
    SGSearchKeywords(studio, SGL(@"studio.keywords", @"custom album covers artist logos artwork photos design effects focus scale"));
    [sections addObject:SGSection(nil, @[SGWithSymbol(studio, @"photo.stack")])];
    return [[SGModPage alloc] initWithTitle:SGL(@"settings.appearance.title", @"Appearance")
        intro:SGRedesignedUIStored()
            ? SGL(@"settings.appearance.intro", @"Explicit badge applies immediately. Restart Spotify to apply Saved mark and some color and layout changes.")
            : SGL(@"settings.appearance.native.intro", @"Hide explicit badge applies immediately. Some color and layout changes require restarting Spotify.")
        sections:sections footer:nil];
}

UIViewController *SGNavbarPage(void) {
    return SGRedesignedUIStored() ? SGRNavbarSettingsPage() : SGNavbarSettingsPage();
}

UIViewController *SGSearchLibrarySettingsPage(void) {
    NSString *title = SGL(@"settings.main.search_library.title", @"Search & Library");
    NSString *search = SGL(@"settings.search_tab.title", @"Search");
    if (SGRedesignedUIStored()) {
        SGModSection *library = SGRLibrarySection();
        return SGRPairedPreviewPage(title, SGRSearchPreview(), SGRLibraryPreview(), @[search, library.title], SGRestartNote,
                                    [SGRSearchSections() arrayByAddingObject:library]);
    }
    return [[SGModPage alloc] initWithTitle:title intro:SGRestartNote sections:@[
        SGSection(search, @[SGOptionRow(SGL(@"settings.privacy.hide_search_carousel.title", @"Hide the video carousel in Search"), nil, SGKeyHideSearchVideos)]),
        SGNativeLibrarySection(),
    ] footer:nil];
}

static UIViewController *translationPage(BOOL redesigned) {
    // The on-device translators lead the services: they need no key or account.
    SGModRow *prompt = SGLyricsTranslationPromptRow();
    NSMutableArray *services = [NSMutableArray arrayWithObject:prompt];
    [services addObjectsFromArray:SGOnDeviceTranslatorRows()];
    [services addObjectsFromArray:
        @[SGLyricsAIServiceRow(SGLyricsAIGemini), SGLyricsAIServiceRow(SGLyricsAIClaude), SGLyricsAIServiceRow(SGLyricsAIOpenAI),
          SGDeepLKeyRow(), SGBingTranslateRow(), SGGoogleTranslateRow()]];
    NSMutableArray *language = [NSMutableArray arrayWithObjects:SGLyricsTranslationLanguageRow(), SGRAutoTranslationRow(), SGRAutoTranslationOrderRow(), nil];
    NSMutableArray *options = [NSMutableArray array];
    if (redesigned) {
        [language addObjectsFromArray:@[SGTranslateEverySongRow(), SGLyricsLanguageRulesRow(), SGTranslateTitlesRow()]];
        [options addObjectsFromArray:@[SGLyricsPronunciationNotationRow(), SGLyricsCulturalNotesRow()]];
    }
    [options addObject:SGSavedTranslationsRow()];
    return [[SGModPage alloc] initWithTitle:SGL(@"settings.lyrics.translation_ai.title", @"Translation & AI") intro:nil sections:@[
        SGSection(SGL(@"settings.lyrics.translation_ai.automatic.header", @"Automatic translation"), language),
        SGNotedSection(SGL(@"settings.lyrics.translation_ai.services.header", @"Services"), services,
                       redesigned ? SGL(@"settings.lyrics.ai.footer", @"Write Pronunciation and Explain References in the lyrics' menu use Gemini, Claude or your AI service, on your own key. What they write is kept for the song.") : nil),
        SGSection(SGL(@"settings.lyrics.translation_ai.options", @"Options & storage"), options),
    ] footer:nil];
}

// Pronunciation, romanized lines, translation, word sweeping and line meanings exist only in the redesign's lyrics view.
static UIViewController *lyricsPage(void) {
    BOOL redesigned = SGRedesignedUIStored();
    NSMutableArray<SGModSection *> *sections = [NSMutableArray array];
    SGModSection *timing = SGNotedSection(SGL(@"settings.lyrics.timing.header", @"Timing"), @[SGLyricsDelayRow()],
        redesigned ? SGL(@"settings.lyrics.timing.footer.redesigned", @"Every line shows this much later than the song, for Bluetooth headphones that play a little behind the lyrics. "
                         @"Sync in the lyrics' corner menu adds an offset for one song, and one for the headphones it plays through. Applies at once.")
                   : SGL(@"settings.lyrics.timing.footer", @"Every line shows this much later than the song, for Bluetooth headphones that play a little behind the lyrics. Applies at once."));
    if (redesigned) {
        SGModRow *backing = SGOptionRow(SGL(@"settings.lyrics.progressive_backing.title", @"Show backing vocals on cue"),
                                        SGL(@"settings.lyrics.progressive_backing.subtitle", @"Keep sub-lyrics hidden until they are sung"), SGRKeyLyricsProgressiveBacking);
        backing.changed = ^(BOOL on) { [NSNotificationCenter.defaultCenter postNotificationName:SGRLyricsTextDidChangeNotification object:nil]; };
        [sections addObject:SGNotedSection(SGL(@"settings.lyrics.display.header", @"Display"), @[
                SGWithNew(named(SGPageRow(SGL(@"settings.lyricsstyle.title", @"Lyrics styles"), ^UIViewController *{ return SGRLyricsStylesSettingsPage(); }), @"lyricsstyles"), @"lyricsStyles"),
                SGRLyricsTextSizesRow(), SGLyricsWordTimingRow(), SGLyricsRomanisedRow(),
                SGLyricsAlphabetRow(), SGLyricsJapaneseReadingRow(), SGLyricsFuriganaRow(), SGRLyricsKeepAwakeRow(), SGRLyricsFullRateRow(),
                SGOptionRow(SGL(@"settings.lyrics.break_labels.title", @"Name the breaks"), SGL(@"settings.lyrics.break_labels.subtitle", @"Intro, Interlude or Outro beside the dots"), SGRKeyLyricsBreakLabels),
                backing,
                SGRLyricsHideRow(),
                SGRLyricsKeepMicRow(),
                SGSwitchRow(SGL(@"settings.lyrics.landscape.title", @"Landscape lyrics"), SGL(@"settings.lyrics.landscape.subtitle", @"Turn the phone with the lyrics open"), SGRKeyLyricsLandscape)],
                SGL(@"settings.lyrics.pronunciation.alphabet.footer", @"Hangul reads Japanese and Chinese offline, replacing the Japanese reading choice. Other languages keep their usual readings. Applies at once."))];
    } else {
        [sections addObject:SGSection(SGL(@"settings.lyrics.display.header", @"Display"), @[SGGlassLyricsRow()])];
    }
    [sections addObject:timing];
    SGModRow *translation = named(SGPageRow(SGL(@"settings.lyrics.translation_ai.title", @"Translation & AI"),
        ^UIViewController *{ return translationPage(redesigned); }), @"lyrics.translation");
    translation.value = SGLyricsTranslationLanguageRow().value;
    [sections addObject:SGSection(nil, redesigned ? @[translation, SGLyricsMeaningsRow()] : @[translation])];
    [sections addObjectsFromArray:SGLyricsSourcesSections(redesigned)];
    // The redesign's page leads with its lyrics playing in the look the page sets, and that look's presets.
    if (redesigned) return SGRLyricsSettingsPage(SGL(@"settings.lyrics.title", @"Lyrics"), SGL(@"settings.lyrics.intro", @"The look, romanization, furigana, estimated word timing, delay and automatic translation apply without restarting. Other changes may need a Spotify restart."), sections);
    return [[SGModPage alloc] initWithTitle:SGL(@"settings.lyrics.title", @"Lyrics") intro:SGRestartNote sections:sections footer:nil];
}

UIViewController *SGLyricsSettingsPage(void) {
    return lyricsPage();
}

UIViewController *SGPlaybackSettingsPage(void) {
    SGModRow *blocked = named(SGPageRow(SGL(@"settings.player.blocked_artists.title", @"Blocked artists"), ^UIViewController *{ return SGArtistBlockSettingsPage(); }), @"player.blockedartists");
    blocked.value = ^NSString *{
        return SGFlag(SGKeyArtistBlock, NO) ? @(SGBlockedArtists().count).stringValue : SGL(@"common.off", @"Off");
    };
    SGModRow *songs = named(SGPageRow(SGL(@"settings.songblock.title", @"Blocked songs"), ^UIViewController *{ return SGSongBlockSettingsPage(); }), @"player.blockedsongs");
    songs.value = ^NSString *{ return @(SGBlockedSongs().count).stringValue; };

    SGModRow *local = named(SGPageRow(SGL(@"settings.localfiles.title", @"Local files"), ^UIViewController *{ return SGLocalFilesSettingsPage(); }), @"player.localfiles");
    local.value = ^NSString *{ return @(SGLocalAudioImportedNames(SGLocalAudioFolder(), NSUserDefaults.standardUserDefaults).count).stringValue; };
    SGModRow *addons = named(SGPageRow(SGL(@"settings.lossless.addons.title", @"Lossless add-ons"), ^UIViewController *{ return SGLosslessAddonsSettingsPage(); }), @"player.losslessaddons");
    addons.value = ^NSString *{ return SGLosslessAddonsSummary(); };
    addons.waitsOn = SGKeyLossless;
    return [[SGModPage alloc] initWithTitle:SGL(@"settings.playback.title", @"Playback & local files") intro:nil sections:@[
        SGPlaybackRulesSection(blocked, songs),
        SGNotedSection(SGL(@"settings.playback.local", @"Local audio & lossless"), @[
            SGOptionRow(SGL(@"settings.lossless.files.title", @"Lossless files"), SGL(@"settings.lossless.files.subtitle", @"Your own FLACs in place of Spotify's stream"), SGKeyLossless),
            addons,
            local,
        ], SGL(@"settings.lossless.footer", @"Put FLAC or ALAC files in Files › Spotify › Lossless. A file plays when its title and length match the song "
           @"and its sound matches what Spotify plays, from about 4 s after the song starts or you seek. Spotify still "
           @"streams its own copy, at its lowest quality while the next song has a file. Karaoke and speeds other than "
           @"1x keep Spotify's sound. Applies after you restart Spotify.")),
        SGSection(SGL(@"settings.playback.data", @"Data & prefetch"), @[SGLoadAheadRow(),
            SGOptionRow(SGL(@"settings.player.motion_low_data.title", @"Download in Low Data Mode"),
                SGL(@"settings.player.motion_low_data.subtitle", @"Up to about 7 MB a song. Applies to animated artwork throughout Retrine."), SGKeyMotionLowData),
            SGSearchIdentified(SGMotionSourcesRow(), SGKeyMotionSources)]),
    ] footer:nil];
}

static SGModSection *queueToastSection(void) {
    NSString *heading = SGL(@"settings.player.queue_toast.title", @"“Added to Queue” notification");
    NSString *standard = SGL(@"menu.default", @"Default");
    NSArray *styles = @[standard, SGL(@"settings.player.queue_toast.compact", @"Compact"), SGL(@"common.off", @"Off")];
    SGModRow *style = SGChoiceRow(heading, nil, SGKeyQueueToastStyle, styles, SGQueueToastDefault);
    SGSearchKeywords(style, [styles componentsJoinedByString:@" "]);
    NSMutableArray *times = [NSMutableArray arrayWithObject:standard];
    for (NSInteger seconds = 1; seconds <= SGQueueToastMaxSeconds; seconds++) {
        [times addObject:[NSString stringWithFormat:SGL(@"settings.player.queue_toast.seconds", @"%ld s"), (long)seconds]];
    }
    SGModRow *duration = SGChoiceRow(SGL(@"settings.player.queue_toast.duration", @"Display duration"), nil, SGKeyQueueToastSeconds, times, 0);
    SGModRow *swipe = SGOptionRow(SGL(@"settings.player.queue_toast.swipe", @"Swipe down to dismiss"), nil, SGKeyQueueToastSwipe);
    SGSearchIdentified(style, SGKeyQueueToastStyle);
    SGSearchIdentified(duration, SGKeyQueueToastSeconds);
    SGSearchKeywords(duration, heading);
    SGSearchKeywords(swipe, heading);
    return SGNotedSection(nil, @[style, duration, swipe],
        SGL(@"settings.player.queue_toast.footer", @"Applies to the next queue confirmation. Other notifications stay unchanged."));
}

UIViewController *SGPlayerSettingsPage(void) {
    BOOL native = !SGRedesignedUIStored();
    SGModRow *remember = SGSwitchRow(SGL(@"settings.player.remember_speed.title", @"Remember Speed & Pitch"),
        SGL(@"settings.player.remember_speed.subtitle", @"Restore your last slider values when Spotify opens again."), SGKeyRememberSpeedPitch);
    remember.changed = ^(BOOL on) { SGPlayerRememberSpeedPitchChanged(on); };
    SGSearchKeywords(remember, SGL(@"settings.player.remember_speed.keywords", @"playback rate tempo semitones persist sliders"));
    // AirPods gestures, the lock screen widget and Vibrations have rows of their own on Mod Settings' main page.
    NSMutableArray<SGModSection *> *sections = [NSMutableArray arrayWithObject:SGSection(nil, @[
        named(SGPageRow(SGL(@"settings.player.gestures.title", @"Gestures"), ^UIViewController *{ return SGGesturesSettingsPage(); }), @"player.gestures"),
        SGWithTile(remember, @"speedometer", UIColor.systemOrangeColor),
    ])];
    if (native) {
        [sections addObject:SGSection(nil, @[
            named(SGPageRow(SGL(@"settings.player.mini_player.header", @"Mini player"), ^UIViewController *{ return SGNowPlayingBarSettingsPage(); }), @"player.nowplayingbar"),
            named(SGPageRow(SGL(@"settings.player.queue_devices.title", @"Queue & devices"), ^UIViewController *{ return SGQueueSettingsPage(); }), @"player.queue"),
        ])];
        [sections addObjectsFromArray:SGNativePlayerScreenSections()];
    }
    [sections addObject:queueToastSection()];
    // Switch to video is the same chip of Spotify's player under either look: a row here, and in the redesign one of the
    // Buttons chips with its Shuffle and Repeat (the native look's are in its Hide on the player section, with their own keys).
    if (!native) [sections addObject:SGRPlayerButtonsSection()];
    // Spotify's full screen cover a tap on the player's cover opens, under either look.
    [sections addObject:SGSection(nil, @[
        SGShownRow(SGL(@"settings.player.full_screen_cover.title", @"Full screen cover on tap"),
                   SGL(@"settings.player.full_screen_cover.subtitle", @"A tap on the cover shows it alone. Off while Gestures is on."),
                   SGKeyHideFullScreenCover),
    ])];
    // The audio quality badge under the progress bar, under either look and at once (Shared/Player/AudioQuality.h).
    SGModRow *quality = SGOptionRow(SGL(@"settings.player.audio_quality.title", @"Audio quality"),
                                    SGL(@"settings.player.audio_quality.subtitle", @"The quality Spotify plays the song in, under the progress bar"),
                                    SGKeyPlayerAudioQuality);
    quality.changed = ^(BOOL on) { SGAudioQualitySettingChanged(); };
    [sections addObject:SGNotedSection(nil, @[quality],
        SGL(@"settings.player.audio_quality.footer", @"Applies at once. Tap the badge for the sample rate and where the song comes from. "
            @"With Lossless files on, it still shows what Spotify streams, not your file."))];

    // The redesign's page leads with a card of its player and the background's control, the background's
    // rows and the Mini player section under it.
    if (!native) return SGRPlayerSettingsPage(sections);
    SGModPage *page = [[SGModPage alloc] initWithTitle:SGL(@"settings.player.title", @"Player") intro:SGRestartNote sections:sections footer:nil];
    page.tiles = YES;
    return page;
}

UIViewController *SGDJSettingsPage(void) {
    NSString *card = SGL(@"settings.home.hide.dj_card.title", @"DJ card");
    BOOL redesigned = SGRedesignedUIStored();
    NSArray *home = redesigned ? @[SGShownRow(card, nil, SGRKeyHomeHideDJ)] : @[
        SGHideRow(card, nil, SGHideHomeDJ),
        SGKillRow(SGL(@"settings.home.hide.dj_button.title", @"DJ button"), @"ios-home-evopage-impl.idj_show_dj_button"),
        SGKillRow(SGL(@"settings.home.hide.dj_beta_badge.title", @"DJ beta badge"), @"ios-home-evopage-impl.dj_mdc_beta_badge_enabled"),
    ];
    NSString *heading = redesigned ? SGL(@"settings.home.on_home.header", @"On Home") : SGL(@"settings.home.hide.header", @"Hide on Home");
    NSMutableArray *sections = [@[SGDJSettingsSection(), SGSection(heading, home)] mutableCopy];
    SGModSection *labs = SGDJLabsSection();
    if (labs) [sections addObject:labs];
    return [[SGModPage alloc] initWithTitle:SGL(@"settings.dj.section", @"DJ") intro:SGRestartNote sections:sections footer:nil];
}
