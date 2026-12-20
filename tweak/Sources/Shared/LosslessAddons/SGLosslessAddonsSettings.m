// Settings › Playback & local files › Lossless add-ons: the add-ons in the order they are asked, how a song starts
// without its file, and the files they gave.
#import "SGLosslessAddons.h"
#import "SGAddonInternal.h"
#import "SGAddonClient.h"
#import "Core/SGCore.h"
#import "Settings/SGModPage.h"
#import "Settings/SGPageStyle.h"
#import "Shared/Lossless/SGLossless.h"
#import <objc/runtime.h>

static void fill(SGModPage *page);

static void present(UIAlertController *alert, UIView *source) {
    UIViewController *top = SGTopController();
    if (!top) return;
    UIView *anchor = source ?: top.view;
    alert.popoverPresentationController.sourceView = anchor;
    alert.popoverPresentationController.sourceRect = anchor.bounds;
    SGPresentDark(alert);
    [top presentViewController:alert animated:YES completion:nil];
}

static void inform(NSString *title, NSString *message) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"common.ok", @"OK") style:UIAlertActionStyleCancel handler:nil]];
    present(alert, nil);
}

static NSString *sizeText(long long bytes) {
    return [NSByteCountFormatter stringFromByteCount:bytes countStyle:NSByteCountFormatterCountStyleFile];
}

NSString *SGLosslessAddonsSummary(void) {
    if (!SGFlag(SGKeyLosslessAddons, NO)) return SGL(@"common.off", @"Off");
    NSUInteger on = 0;
    for (SGAddon *addon in SGAddonsLoad()) if (addon.enabled) on++;
    return [NSString stringWithFormat:SGL(@"settings.lossless.addons.count.format", @"%lu on"), (unsigned long)on];
}

#pragma mark - adding and testing

// Reads the manifest, and when there is none, whether a search answers: an add-on that searches is usable.
static void probe(SGAddon *addon, void (^done)(NSString *name, NSString *detail, NSString *problem)) {
    SGAddonClient *client = [SGAddonClient clientFor:addon];
    [client manifest:^(NSDictionary *manifest, NSString *error) {
        NSString *name = [manifest[@"name"] isKindOfClass:NSString.class] && [manifest[@"name"] length] ? manifest[@"name"] : nil;
        NSString *version = [manifest[@"version"] isKindOfClass:NSString.class] ? manifest[@"version"] : nil;
        [client search:@"music" title:@"" artist:@"" done:^(NSArray<NSDictionary *> *rows, SGAddonAnswer answer, NSString *why) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (answer == SGAddonAnswerFailed) {
                    done(name, nil, why ?: error ?: @"?");
                    return;
                }
                NSString *found = [NSString stringWithFormat:SGL(@"settings.lossless.addons.test.results.format", @"A test search found %lu songs."),
                                   (unsigned long)rows.count];
                NSString *about = name ? [NSString stringWithFormat:@"%@%@", name, version.length ? [@" v" stringByAppendingString:version] : @""]
                                       : SGL(@"settings.lossless.addons.test.no_manifest", @"No manifest, but search works.");
                done(name, [NSString stringWithFormat:@"%@\n%@", about, found], nil);
            });
        }];
    }];
}

static void addAddon(SGModPage *page) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:SGL(@"settings.lossless.addons.add.title", @"Add an add-on")
        message:SGL(@"settings.lossless.addons.add.message", @"Paste the add-on's address, the same one you use in BitChord. It is kept in the Keychain and never shown in logs.")
        preferredStyle:UIAlertControllerStyleAlert];
    __weak UIAlertController *weakAlert = alert;
    UIAlertAction *add = [UIAlertAction actionWithTitle:SGL(@"settings.lossless.addons.add.button", @"Add") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *base = SGAddonNormalizeBase(weakAlert.textFields.firstObject.text ?: @"");
        if (!base) return;
        SGAddon *addon = [SGAddon new];
        addon.identifier = NSUUID.UUID.UUIDString;
        addon.url = base;
        addon.name = addon.host;
        addon.enabled = YES;
        __weak SGModPage *weakPage = page;
        probe(addon, ^(NSString *name, NSString *detail, NSString *problem) {
            if (problem) {
                inform(SGL(@"settings.lossless.addons.add.failed", @"Couldn't add it"), problem);
                return;
            }
            if (name) addon.name = name;
            NSMutableArray *addons = [SGAddonsLoad() mutableCopy];
            [addons addObject:addon];
            if (!SGAddonsSave(addons)) {
                inform(SGL(@"settings.lossless.addons.add.failed", @"Couldn't add it"), SGL(@"settings.lossless.addons.keychain", @"The Keychain refused to keep it."));
                return;
            }
            SGAddonsListChanged();
            SGAddonLog(@"added %@ (%@)", addon.name, SGAddonRedact(addon.url));
            SGModPage *current = weakPage;
            if (current) fill(current);
            inform(addon.name, detail);
        });
    }];
    add.enabled = NO;
    __weak UIAlertAction *weakAdd = add;
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"https://…/manifest.json";
        field.keyboardType = UIKeyboardTypeURL;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        [field addAction:[UIAction actionWithHandler:^(UIAction *action) {
            weakAdd.enabled = SGAddonNormalizeBase(weakAlert.textFields.firstObject.text ?: @"") != nil;
        }] forControlEvents:UIControlEventEditingChanged];
    }];
    [alert addAction:add];
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"common.cancel", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    present(alert, nil);
}

static void changeList(SGModPage *page, void (^change)(NSMutableArray<SGAddon *> *addons)) {
    NSMutableArray<SGAddon *> *addons = [SGAddonsLoad() mutableCopy];
    change(addons);
    if (!SGAddonsSave(addons)) inform(SGL(@"settings.lossless.addons.title", @"Lossless add-ons"), SGL(@"settings.lossless.addons.keychain", @"The Keychain refused to keep it."));
    fill(page);
}

static NSUInteger indexOf(NSArray<SGAddon *> *addons, NSString *identifier) {
    return [addons indexOfObjectPassingTest:^BOOL(SGAddon *addon, NSUInteger index, BOOL *stop) {
        return [addon.identifier isEqualToString:identifier];
    }];
}

static void addonMenu(SGModPage *page, SGAddon *addon, NSUInteger index, NSUInteger count) {
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:addon.name message:addon.host
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak SGModPage *weakPage = page;
    NSString *identifier = addon.identifier;
    [sheet addAction:[UIAlertAction actionWithTitle:SGL(@"settings.lossless.addons.test", @"Test") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        probe(addon, ^(NSString *name, NSString *detail, NSString *problem) {
            inform(addon.name, problem ? [NSString stringWithFormat:SGL(@"settings.lossless.addons.test.failed.format", @"It doesn't answer: %@"), problem] : detail);
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:addon.enabled ? SGL(@"settings.lossless.addons.turn_off", @"Turn off") : SGL(@"settings.lossless.addons.turn_on", @"Turn on")
                                              style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        SGModPage *current = weakPage;
        if (!current) return;
        changeList(current, ^(NSMutableArray<SGAddon *> *addons) {
            NSUInteger at = indexOf(addons, identifier);
            if (at != NSNotFound) addons[at].enabled = !addons[at].enabled;
        });
        SGAddonsListChanged();
    }]];
    if (index > 0) {
        [sheet addAction:[UIAlertAction actionWithTitle:SGL(@"settings.lossless.addons.move_up", @"Ask earlier") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            SGModPage *current = weakPage;
            if (!current) return;
            changeList(current, ^(NSMutableArray<SGAddon *> *addons) {
                NSUInteger at = indexOf(addons, identifier);
                if (at != NSNotFound && at > 0) [addons exchangeObjectAtIndex:at withObjectAtIndex:at - 1];
            });
        }]];
    }
    if (index + 1 < count) {
        [sheet addAction:[UIAlertAction actionWithTitle:SGL(@"settings.lossless.addons.move_down", @"Ask later") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            SGModPage *current = weakPage;
            if (!current) return;
            changeList(current, ^(NSMutableArray<SGAddon *> *addons) {
                NSUInteger at = indexOf(addons, identifier);
                if (at != NSNotFound && at + 1 < addons.count) [addons exchangeObjectAtIndex:at withObjectAtIndex:at + 1];
            });
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:SGL(@"common.remove", @"Remove") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        SGModPage *current = weakPage;
        if (!current) return;
        changeList(current, ^(NSMutableArray<SGAddon *> *addons) {
            NSUInteger at = indexOf(addons, identifier);
            if (at != NSNotFound) [addons removeObjectAtIndex:at];
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:SGL(@"common.cancel", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    present(sheet, nil);
}

#pragma mark - the page

static void deleteSaved(SGModPage *page) {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:SGL(@"settings.lossless.addons.delete.title", @"Delete saved songs?")
        message:SGL(@"settings.lossless.addons.delete.message", @"Removes the files your add-ons gave from the Lossless folder. Your own files stay.")
        preferredStyle:UIAlertControllerStyleAlert];
    __weak SGModPage *weakPage = page;
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"settings.lossless.addons.delete.button", @"Delete") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        SGAddonsDeleteSaved(^(NSUInteger count) {
            SGModPage *current = weakPage;
            if (current) fill(current);
        });
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:SGL(@"common.cancel", @"Cancel") style:UIAlertActionStyleCancel handler:nil]];
    present(alert, nil);
}

static NSString *sg_usage;   // "12 songs · 410 MB", read when the page fills
static char kListSection;

// The add-ons' rows: one each, in the order they are asked, then Add.
static NSArray<SGModRow *> *listRows(SGModPage *page) {
    __weak SGModPage *weakPage = page;
    NSArray<SGAddon *> *addons = SGAddonsLoad();
    NSMutableArray<SGModRow *> *list = [NSMutableArray array];
    [addons enumerateObjectsUsingBlock:^(SGAddon *addon, NSUInteger index, BOOL *stop) {
        NSDate *resting = [SGAddonClient clientFor:addon].restingUntil;
        NSString *state = !addon.enabled ? SGL(@"common.off", @"Off")
            : resting ? [NSString stringWithFormat:SGL(@"settings.lossless.addons.resting.format", @"Resting until %@"), SGAddonTimeOfDay(resting)]
            : nil;
        NSString *subtitle = state ? [NSString stringWithFormat:@"%@ · %@", addon.host, state] : addon.host;
        SGModRow *row = SGActionRow([NSString stringWithFormat:@"%lu. %@", (unsigned long)index + 1, addon.name], subtitle, ^{
            SGModPage *current = weakPage;
            if (current) addonMenu(current, addon, index, addons.count);
        });
        if (!addon.enabled) row.color = UIColor.secondaryLabelColor;
        [list addObject:row];
    }];
    [list addObject:SGWithSymbol(SGActionRow(SGL(@"settings.lossless.addons.add.row", @"Add an add-on…"), nil, ^{
        SGModPage *current = weakPage;
        if (current) addAddon(current);
    }), @"plus")];
    return list;
}

static void readUsage(SGModPage *page) {
    __weak SGModPage *weakPage = page;
    SGAddonsUsage(^(NSUInteger count, long long bytes) {
        sg_usage = [NSString stringWithFormat:SGL(@"settings.lossless.addons.saved.format", @"%lu songs · %@"), (unsigned long)count, sizeText(bytes)];
        [weakPage tick];
    });
}

// After the list or the saved files changed: the add-ons' rows again, and what is saved.
static void fill(SGModPage *page) {
    SGModSection *section = objc_getAssociatedObject(page, &kListSection);
    section.rows = listRows(page);
    [page refreshVisibility];
    readUsage(page);
}

UIViewController *SGLosslessAddonsSettingsPage(void) {
    __block __weak SGModPage *weakPage = nil;

    SGModRow *use = SGOptionRow(SGL(@"settings.lossless.addons.use.title", @"Use add-ons"),
                                SGL(@"settings.lossless.addons.use.subtitle", @"Find a FLAC for songs with no file of yours"), SGKeyLosslessAddons);

    NSArray *starts = @[SGL(@"settings.lossless.addons.start.spotify", @"Play Spotify first"),
                        SGL(@"settings.lossless.addons.start.wait", @"Wait for lossless")];
    SGModRow *start = SGChoiceRow(SGL(@"settings.lossless.addons.start.title", @"Start of song"), nil, SGKeyLosslessAddonsStart, starts, 0);
    start.choiceNotes = @[
        SGL(@"settings.lossless.addons.start.spotify.note", @"The song starts at once on Spotify's sound and switches to the FLAC once it is downloaded and lined up."),
        SGL(@"settings.lossless.addons.start.wait.note", @"A song whose FLAC isn't on the phone yet waits, paused, until it is. Songs fetched ahead never wait."),
    ];
    start.choiceFooter = SGL(@"settings.lossless.addons.start.footer", @"Either way, lining the FLAC up with the song takes about 4 s of Spotify's own sound.");
    SGModRow *wait = SGSliderRow(SGL(@"settings.lossless.addons.wait.title", @"Longest wait"), SGL(@"settings.lossless.addons.wait.subtitle", @"Then Spotify's sound plays"), 5, 30, 5,
        ^double { return MAX(5, MIN(30, SGInt(SGKeyLosslessAddonsWait, 15))); },
        ^(double value) { SGSetInt(SGKeyLosslessAddonsWait, lround(value)); },
        ^NSString *(double value) { return [NSString stringWithFormat:SGL(@"settings.lossless.addons.seconds.format", @"%ld s"), lround(value)]; });
    wait.visible = ^BOOL { return SGInt(SGKeyLosslessAddonsStart, 0) == 1; };

    SGModRow *ahead = SGSliderRow(SGL(@"settings.lossless.addons.ahead.title", @"Songs fetched ahead"), SGL(@"settings.lossless.addons.ahead.subtitle", @"From your queue, so they switch over sooner"), 0, 3, 1,
        ^double { return MAX(0, MIN(3, SGInt(SGKeyLosslessAddonsAhead, 2))); },
        ^(double value) { SGSetInt(SGKeyLosslessAddonsAhead, lround(value)); },
        ^NSString *(double value) { return [NSString stringWithFormat:@"%ld", lround(value)]; });
    SGModRow *wifi = SGOptionRow(SGL(@"settings.lossless.addons.wifi.title", @"Wi-Fi only"),
                                 SGL(@"settings.lossless.addons.wifi.subtitle", @"No add-on downloads over mobile data"), SGKeyLosslessAddonsWiFiOnly);
    NSMutableArray<NSString *> *caps = [NSMutableArray array];
    for (NSNumber *cap in SGLosslessAddonsCaps()) [caps addObject:sizeText(cap.longLongValue)];
    SGModRow *cap = SGChoiceRow(SGL(@"settings.lossless.addons.cap.title", @"Storage limit"),
                                SGL(@"settings.lossless.addons.cap.subtitle", @"The songs played longest ago go first"), SGKeyLosslessAddonsCap, caps, 2);
    SGModRow *saved = SGStatRow(SGL(@"settings.lossless.addons.saved.title", @"Saved"), ^NSString *{ return sg_usage ?: @"…"; });
    SGModRow *clear = SGActionRow(SGL(@"settings.lossless.addons.delete.row", @"Delete saved songs"), nil, ^{
        SGModPage *current = weakPage;
        if (current) deleteSaved(current);
    });
    clear.color = UIColor.systemRedColor;

    SGModRow *copyLog = SGStatActionRow(SGL(@"settings.lossless.addons.log.copy", @"Copy log"),
        SGL(@"settings.lossless.addons.log.subtitle", @"Each song's steps, to see what went wrong"),
        ^NSString *{ return [NSString stringWithFormat:@"%lu", (unsigned long)SGAddonLogLines().count]; }, ^{
            UIPasteboard.generalPasteboard.string = [SGAddonLogLines() componentsJoinedByString:@"\n"];
            inform(SGL(@"settings.lossless.addons.log.copied", @"Log copied"), nil);
        });

    SGModSection *list = SGNotedSection(SGL(@"settings.lossless.addons.list.title", @"Add-ons, in the order they're asked"), @[],
        SGL(@"settings.lossless.addons.list.footer", @"Each gets 4 s before the next is asked too. One that says \"too many requests\" rests for 3 to 15 minutes. Tap one to test, move or remove it."));
    NSString *intro = SGFlag(SGKeyLossless, NO) ? nil
        : SGL(@"settings.lossless.addons.needs_lossless", @"Turn on Lossless files in Playback & local files and restart Spotify first.");
    SGModPage *page = [[SGModPage alloc] initWithTitle:SGL(@"settings.lossless.addons.title", @"Lossless add-ons") intro:intro sections:@[
        SGNotedSection(nil, @[use], SGL(@"settings.lossless.addons.use.footer",
            @"When a song has no FLAC or ALAC of yours, your add-ons are asked for one, one at a time in the order below. The first good copy "
            @"is downloaded to the Lossless folder and plays in place of Spotify's stream. Add-ons get the song's title, artist and length, nothing else.")),
        list,
        SGSection(SGL(@"settings.lossless.addons.start.section", @"Start of song"), @[start, wait]),
        SGSection(SGL(@"settings.lossless.addons.downloads.section", @"Downloads"), @[ahead, wifi, cap, saved, clear]),
        SGSection(SGL(@"settings.lossless.addons.log.section", @"Log"), @[copyLog]),
    ] footer:nil];
    weakPage = page;
    objc_setAssociatedObject(page, &kListSection, list, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    // The page reads its rows again as it first appears.
    list.rows = listRows(page);
    readUsage(page);
    return page;
}
