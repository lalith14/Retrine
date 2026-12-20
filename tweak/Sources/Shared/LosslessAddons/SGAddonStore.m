// The add-ons the listener added, kept in the Keychain because their addresses carry private tokens.
#import "SGAddonInternal.h"
#import "Core/SGCore.h"
#import "Core/SGKeychain.h"

static NSString *const kService = @"spotifyglass.lossless.addons";
static NSString *const kAccount = @"list";

static NSDictionary *keyQuery(void) {
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
             (__bridge id)kSecAttrService: kService, (__bridge id)kSecAttrAccount: kAccount};
}

static NSArray<SGAddon *> *sg_addons;   // under listLock()

static NSLock *listLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSArray<SGAddon *> *readKeychain(void) {
    NSMutableDictionary *query = [keyQuery() mutableCopy];
    query[(__bridge id)kSecReturnData] = @YES;
    query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef data = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &data);
    id value = CFBridgingRelease(data);
    if (status != errSecSuccess || ![value isKindOfClass:NSData.class]) {
        if (status != errSecItemNotFound && status != errSecSuccess) SGLog(@"lossless add-ons: the Keychain refused the list (%d)", (int)status);
        return @[];
    }
    id list = [NSJSONSerialization JSONObjectWithData:value options:0 error:NULL];
    if (![list isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<SGAddon *> *addons = [NSMutableArray array];
    for (id entry in list) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSString *identifier = entry[@"id"], *url = entry[@"url"], *name = entry[@"name"];
        if (![identifier isKindOfClass:NSString.class] || ![url isKindOfClass:NSString.class]) continue;
        SGAddon *addon = [SGAddon new];
        addon.identifier = identifier;
        addon.url = url;
        addon.name = [name isKindOfClass:NSString.class] && name.length ? name : addon.host;
        addon.enabled = ![entry[@"enabled"] isEqual:@NO];
        [addons addObject:addon];
    }
    return addons;
}

static SGAddon *copied(SGAddon *addon) {
    SGAddon *copy = [SGAddon new];
    copy.identifier = addon.identifier;
    copy.name = addon.name;
    copy.url = addon.url;
    copy.enabled = addon.enabled;
    return copy;
}

static NSArray<SGAddon *> *copies(NSArray<SGAddon *> *addons) {
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:addons.count];
    for (SGAddon *addon in addons) [out addObject:copied(addon)];
    return out;
}

NSArray<SGAddon *> *SGAddonsLoad(void) {
    [listLock() lock];
    if (!sg_addons) sg_addons = readKeychain();
    NSArray<SGAddon *> *out = copies(sg_addons);
    [listLock() unlock];
    return out;
}

BOOL SGAddonsSave(NSArray<SGAddon *> *addons) {
    NSMutableArray *list = [NSMutableArray arrayWithCapacity:addons.count];
    for (SGAddon *addon in addons) {
        [list addObject:@{@"id": addon.identifier ?: NSUUID.UUID.UUIDString, @"name": addon.name ?: addon.host,
                          @"url": addon.url ?: @"", @"enabled": @(addon.enabled)}];
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:list options:0 error:NULL];
    NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if (!text) return NO;
    [listLock() lock];
    OSStatus status = SGStoreDeviceKey(keyQuery(), list.count ? text : nil);
    if (status == errSecSuccess) sg_addons = copies(addons);
    [listLock() unlock];
    if (status != errSecSuccess) SGLog(@"lossless add-ons: the Keychain refused to keep the list (%d)", (int)status);
    return status == errSecSuccess;
}
