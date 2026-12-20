// What the add-on module's files share among themselves (SGLosslessAddons.h is what the rest of the mod sees).
#import <Foundation/Foundation.h>

// One add-on the listener added. `url` is its address as pasted, with /manifest.json taken off; the protocol puts a
// private token in its path, so it is kept in the Keychain and never logged (SGAddonRedact).
@interface SGAddon : NSObject
@property (nonatomic, copy) NSString *identifier;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *url;
@property (nonatomic) BOOL enabled;
@property (nonatomic, readonly) NSString *host;
@end

// The add-ons in the order they are asked, on and off. Any thread.
NSArray<SGAddon *> *SGAddonsLoad(void);
// NO when the Keychain refused.
BOOL SGAddonsSave(NSArray<SGAddon *> *addons);
// `raw` as an add-on address: trimmed, trailing slashes and a trailing *.json file name off. Nil unless http(s) with
// a host.
NSString *SGAddonNormalizeBase(NSString *raw);
// scheme://host/*** — an address fit for a log line.
NSString *SGAddonRedact(NSString *url);

// The add-on log: os_log, and the last lines kept for Settings › Lossless add-ons › Copy log. Any thread.
void SGAddonLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
NSArray<NSString *> *SGAddonLogLines(void);
void SGAddonLogClear(void);

// "3:45" for 225 seconds.
NSString *SGAddonClock(double seconds);
// "22:47", a time of day in the phone's time zone.
NSString *SGAddonTimeOfDay(NSDate *date);
// Milliseconds since `start` (a CFAbsoluteTime).
long SGAddonMs(double start);

// The files the add-ons gave that are in the Lossless folder: how many and their size. `done` on main.
void SGAddonsUsage(void (^done)(NSUInteger count, long long bytes));
// Deletes them; their songs are not asked for again for an hour. `done` on main.
void SGAddonsDeleteSaved(void (^done)(NSUInteger count));
// After an add-on is added or turned on: songs no add-on had are asked for again.
void SGAddonsListChanged(void);
