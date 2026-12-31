// The chain the coordinator asks: it walks the enabled sources in the listener's
// preferred order and answers with the first playable item. The sources never meet —
// each gets its own request object, its own deadline and its own error text, and a
// failure in one never spends the other's budget. Zarz registers its fetcher at
// load; a build without it (the harnesses) simply leaves the hook empty.
#import "ExternalAudio.h"
#import "SGExternalAudioInternal.h"
#import "SGExternalGeeked.h"
#import "SGExternalZarz.h"
#import "SGExternalZarzInternal.h"
#import "Core/SGCore.h"

// The zarz hook: set by SGExternalZarz's +load, nil when the source is not linked.
static SGZarzFetchBlock SGZarzChainFetcher;
void SGExternalChainClearRunMemory(void);

// The retired switch and priority the sources array replaced; read once for the
// carry-over and removed when the array is written.
#define SGKeyExternalAudioZarzEnabled @"spotifyglass.externalAudio.zarz"
#define SGKeyExternalAudioZarzSource @"spotifyglass.externalAudio.source"

void SGExternalChainSetZarzFetcher(SGZarzFetchBlock fetcher) {
    SGZarzChainFetcher = fetcher;
}

SGZarzFetchBlock SGExternalChainZarzFetcher(void) {
    return SGZarzChainFetcher;
}

// The sources the listener asked for, in the order they are asked. The first read
// carries the old zarz switch and priority over, and the old keys leave with it.
NSArray<NSString *> *SGExternalAudioSourcesRead(void) {
    NSArray<NSString *> *stored = [NSUserDefaults.standardUserDefaults
        arrayForKey:SGKeyExternalAudioSources];
    if (stored) return stored;
    BOOL zarzOn = SGInt(SGKeyExternalAudioZarzEnabled, 0) != 0;
    NSInteger priority = SGInt(SGKeyExternalAudioZarzSource, 0);
    stored = !zarzOn ? @[@"geeked"]
        : priority == 2 ? @[@"zarz"]
        : priority == 1 ? @[@"zarz", @"geeked"]
        : @[@"geeked", @"zarz"];
    SGExternalAudioSourcesWrite(stored);
    return stored;
}

void SGExternalAudioSourcesWrite(NSArray<NSString *> *keys) {
    if (!keys.count) keys = @[@"geeked"];
    SGExternalChainClearRunMemory();
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:keys forKey:SGKeyExternalAudioSources];
    // the switch and priority the array replaced
    [defaults removeObjectForKey:SGKeyExternalAudioZarzEnabled];
    [defaults removeObjectForKey:SGKeyExternalAudioZarzSource];
}

// The source order the coordinator keys and looks up session cache entries by.
// Each entry is named for the source that produced it, so one source's file never
// answers the other's request. Keys that name no source here are dropped, and an
// order that survives as empty falls back to geeked.
NSArray<NSString *> *SGExternalSourceOrder(void) {
    NSMutableArray<NSString *> *order = [NSMutableArray array];
    for (NSString *key in SGExternalAudioSourcesRead()) {
        if ([key isEqualToString:@"zarz"] && !SGExternalChainZarzFetcher()) continue;
        if ([key isEqualToString:@"geeked"] || [key isEqualToString:@"zarz"])
            if (![order containsObject:key]) [order addObject:key];
    }
    return order.count ? [order copy] : @[@"geeked"];
}

// The quality rungs, in the order the listener's quality page stores them — dragged
// like the sources, with the ones below the line off. The chain crosses sources at
// every rung — geeked's Atmos, then zarz's, then geeked's hi-res, then zarz's — so a
// source failing one rung hands the same rung to the next source before either of
// them climbs. (geeked's EAC3 variant is a rung only it answers; zarz declines it on
// the spot.) On the metered kind of network, with Wi-Fi-only off, the data saver
// brings the 320 rungs to the front.
static NSString *sgRungOverride;

NSArray<NSString *> *SGExternalAudioLadderRead(void) {
    NSArray<NSString *> *stored = [NSUserDefaults.standardUserDefaults
        arrayForKey:SGKeyExternalAudioLadder];
    if (stored) return stored;
    // carry the retired preferred quality over once
    NSInteger preferred = SGInt(SGKeyExternalAudioQuality, 0);
    NSArray<NSString *> *seeded = preferred == SGExternalAudioQualityLossless
        ? @[@"LOSSLESS"]
        : preferred == SGExternalAudioQualityHiResLossless
        ? @[@"HI_RES_LOSSLESS", @"LOSSLESS"]
        : preferred == SGExternalAudioQualityHigh
        ? @[@"DOLBY_ATMOS_EAC3_HIGH", @"HIGH", @"LOSSLESS"]
        : @[@"DOLBY_ATMOS", @"DOLBY_ATMOS_EAC3_HIGH", @"HI_RES_LOSSLESS", @"LOSSLESS"];
    SGExternalAudioLadderWrite(seeded);
    return seeded;
}

void SGExternalAudioLadderWrite(NSArray<NSString *> *keys) {
    if (!keys.count) keys = @[@"DOLBY_ATMOS", @"DOLBY_ATMOS_EAC3_HIGH", @"HI_RES_LOSSLESS", @"LOSSLESS"];
    SGExternalChainClearRunMemory();
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:keys forKey:SGKeyExternalAudioLadder];
    sgRungOverride = nil;   // an explicit order edit outranks the chip's pick
    [defaults removeObjectForKey:SGKeyExternalAudioQuality];   // the pick the ladder replaced
}

void SGExternalChainSetRungOverride(NSString *rung) {
    sgRungOverride = rung.length ? rung : nil;
}

NSString *SGExternalChainRungOverride(void) {
    return sgRungOverride;
}

static NSArray<NSString *> *SGExternalLadder(void) {
    NSArray<NSString *> *rungs = SGExternalAudioLadderRead();
    if (sgRungOverride && [rungs containsObject:sgRungOverride]) {
        NSMutableArray *ordered = [rungs mutableCopy];
        [ordered removeObject:sgRungOverride];
        [ordered insertObject:sgRungOverride atIndex:0];
        rungs = ordered;
    }
    if (!SGInt(SGKeyExternalAudioWiFiOnly, 1) && !SGExternalNetworkAffordable()
        && SGInt(SGKeyExternalAudioCellular320, 1)) {
        NSMutableArray<NSString *> *lossy = [NSMutableArray new];
        NSMutableArray<NSString *> *rest = [NSMutableArray new];
        for (NSString *rung in rungs)
            ([rung isEqualToString:@"HIGH"] || [rung isEqualToString:@"DOLBY_ATMOS_EAC3_HIGH"])
                ? [lossy addObject:rung] : [rest addObject:rung];
        return [lossy arrayByAddingObjectsFromArray:rest];
    }
    return rungs;
}

// A source that handed over files AVPlayer could not play (or that ended far short of
// the track) twice in a row is cooled down for a while: the other source answers first
// and the failing one moves to the back of the order, without being removed. Success
// clears the record at once. The map lives for the process; the cooldown is minutes.
static const NSTimeInterval kSGSourceCooldown = 10 * 60;
static NSMutableDictionary<NSString *, NSMutableDictionary *> *sgSourceHealth;

static NSMutableDictionary<NSString *, NSMutableDictionary *> *SGSourceHealthMap(void) {
    if (!sgSourceHealth) sgSourceHealth = [NSMutableDictionary new];
    return sgSourceHealth;
}

static BOOL SGSourceIsCooling(NSString *source) {
    NSMutableDictionary *health = SGSourceHealthMap()[source];
    if (!health) return NO;
    NSDate *opened = health[@"openedAt"];
    NSDate *succeeded = health[@"succeededAt"];
    if (![opened isKindOfClass:NSDate.class]) return NO;
    if ([succeeded isKindOfClass:NSDate.class]
        && [succeeded compare:opened] != NSOrderedAscending) return NO;
    if (-[opened timeIntervalSinceNow] >= kSGSourceCooldown) {
        [health removeObjectForKey:@"openedAt"];
        return NO;
    }
    return YES;
}

void SGExternalChainReportFailure(NSString *source) {
    if (!source.length) return;
    NSMutableDictionary *health = SGSourceHealthMap()[source];
    if (!health) {
        health = [NSMutableDictionary new];
        SGSourceHealthMap()[source] = health;
    }
    NSInteger failures = [health[@"failures"] integerValue] + 1;
    health[@"failures"] = @(failures);
    if (failures >= 2 && !SGSourceIsCooling(source)) {
        health[@"openedAt"] = [NSDate date];
        SGLog(@"external: %@ cooled down for %.0f min after %ld bad files",
            source, kSGSourceCooldown / 60.0, (long)failures);
    }
}

void SGExternalChainReportSuccess(NSString *source) {
    if (!source.length) return;
    NSMutableDictionary *health = SGSourceHealthMap()[source];
    if (!health) {
        health = [NSMutableDictionary new];
        SGSourceHealthMap()[source] = health;
    }
    BOOL wasCooling = SGSourceIsCooling(source);
    health[@"failures"] = @0;
    health[@"succeededAt"] = [NSDate date];
    [health removeObjectForKey:@"openedAt"];
    if (wasCooling) SGLog(@"external: %@ is warm again", source);
}

static NSArray<NSString *> *SGExternalHealthyOrder(void) {
    NSArray<NSString *> *order = SGExternalSourceOrder();
    NSMutableArray<NSString *> *healthy = [NSMutableArray new];
    NSMutableArray<NSString *> *cooling = [NSMutableArray new];
    for (NSString *source in order) {
        if (SGSourceIsCooling(source)) [cooling addObject:source];
        else [healthy addObject:source];
    }
    [healthy addObjectsFromArray:cooling];
    return healthy.count ? healthy : order;
}

// The last (source, quality) that played a track cleanly, kept across launches so a
// replayed or cache-cleared song goes straight back to the run that worked instead of
// walking the whole ladder again. Cleared whenever the listener edits sources or quality.
#define SGKeyExternalAudioRunMemory @"spotifyglass.externalAudio.runMemory"
static const NSUInteger kSGRunMemoryCap = 500;
static NSMutableDictionary *sgRunMemory;

static NSMutableDictionary *SGRunMemoryMap(void) {
    if (sgRunMemory) return sgRunMemory;
    id stored = [NSUserDefaults.standardUserDefaults objectForKey:SGKeyExternalAudioRunMemory];
    sgRunMemory = [stored isKindOfClass:NSDictionary.class] ? [stored mutableCopy]
        : [NSMutableDictionary new];
    return sgRunMemory;
}

void SGExternalChainClearRunMemory(void) {
    sgRunMemory = nil;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:SGKeyExternalAudioRunMemory];
}

void SGExternalRememberRun(NSString *trackKey, NSString *source, NSString *quality) {
    if (!trackKey.length || !source.length) return;
    NSMutableDictionary *map = SGRunMemoryMap();
    map[trackKey] = @{ @"source": source,
                       @"quality": quality.length ? quality : @"",
                       @"at": [NSDate date] };
    if (map.count > kSGRunMemoryCap) {
        NSString *oldestKey = nil;
        NSDate *oldestDate = nil;
        for (NSString *key in map) {
            NSDictionary *entry = map[key];
            NSDate *at = [entry isKindOfClass:NSDictionary.class]
                && [entry[@"at"] isKindOfClass:NSDate.class] ? entry[@"at"] : nil;
            if (!oldestKey || !at || (oldestDate && [at compare:oldestDate] == NSOrderedAscending)) {
                oldestKey = key;
                oldestDate = at;
            }
        }
        if (oldestKey) [map removeObjectForKey:oldestKey];
    }
    [NSUserDefaults.standardUserDefaults setObject:[map copy] forKey:SGKeyExternalAudioRunMemory];
}

static void SGExternalChainRun(NSArray<NSString *> *order, NSUInteger orderIndex,
                               NSArray<NSString *> *ladder, NSUInteger tierIndex,
                               NSString *title, NSString *artist, NSString *album,
                               NSString *isrc, NSInteger durationSeconds,
                               NSMutableDictionary<NSString *, NSString *> *failures,
                               void (^done)(SGExternalStream *_Nullable, NSString *_Nullable)) {
    if (tierIndex >= ladder.count) {
        NSMutableArray *parts = [NSMutableArray new];
        for (NSString *source in order)
            if (failures[source]) [parts addObject:[NSString stringWithFormat:@"%@: %@",
                source, failures[source]]];
        done(nil, parts.count ? [parts componentsJoinedByString:@"; "] : @"no source answered");
        return;
    }
    if (orderIndex >= order.count) {
        SGExternalChainRun(order, 0, ladder, tierIndex + 1, title, artist, album, isrc,
            durationSeconds, failures, done);
        return;
    }
    NSString *source = order[orderIndex];
    NSString *tier = ladder[tierIndex];
    void (^next)(SGExternalStream *, NSString *) = ^(SGExternalStream *stream, NSString *error) {
        if (stream) {
            if (!stream.source.length) stream.source = source;
            done(stream, nil);
            return;
        }
        if (error.length && !failures[source]) failures[source] = error;
        SGExternalChainRun(order, orderIndex + 1, ladder, tierIndex, title, artist, album,
            isrc, durationSeconds, failures, done);
    };
    if ([source isEqualToString:@"zarz"]) {
        SGZarzFetchBlock fetcher = SGExternalChainZarzFetcher();
        if (!fetcher) {
            next(nil, @"the source is not available");
            return;
        }
        fetcher(title, artist, album, isrc, durationSeconds, SGExternalAudioPreferredQuality(), tier, next);
        return;
    }
    SGExternalGeekedRequest *request = [SGExternalGeekedRequest new];
    request.title = title;
    request.artist = artist;
    request.album = album;
    request.isrc = isrc;
    request.durationSeconds = durationSeconds;
    request.quality = SGExternalAudioPreferredQuality();
    SGExternalGeekedFetchTier(request, tier, next);
}

void SGExternalFetchStreamForTrack(NSString *trackKey, NSString *title, NSString *artist,
                                    NSString *album, NSString *isrc, NSInteger durationSeconds,
                                    NSInteger quality, NSString *skipSource,
                                    void (^done)(SGExternalStream *_Nullable stream,
                                                 NSString *_Nullable error)) {
    NSArray<NSString *> *order = SGExternalHealthyOrder();
    if (skipSource.length && order.count > 1) {
        NSMutableArray<NSString *> *filtered = [order mutableCopy];
        [filtered removeObject:skipSource];
        if (filtered.count) order = filtered;
    }
    NSArray<NSString *> *ladder = SGExternalLadder();
    if (trackKey.length) {
        NSDictionary *memory = SGRunMemoryMap()[trackKey];
        if ([memory isKindOfClass:NSDictionary.class]) {
            NSString *source = [memory[@"source"] isKindOfClass:NSString.class]
                ? memory[@"source"] : nil;
            NSString *rung = [memory[@"quality"] isKindOfClass:NSString.class]
                ? memory[@"quality"] : nil;
            if (source.length && order.count > 1 && [order containsObject:source]) {
                NSMutableArray<NSString *> *reordered = [order mutableCopy];
                [reordered removeObject:source];
                [reordered insertObject:source atIndex:0];
                order = reordered;
            }
            // An explicit quality edit or the chip's transient pick outranks the memory.
            if (!sgRungOverride && rung.length && [ladder containsObject:rung]) {
                NSMutableArray<NSString *> *reordered = [ladder mutableCopy];
                [reordered removeObject:rung];
                [reordered insertObject:rung atIndex:0];
                ladder = reordered;
            }
        }
    }
    SGExternalChainRun(order, 0, ladder, 0, title, artist, album, isrc,
        durationSeconds, [NSMutableDictionary new], done);
}

void SGExternalFetchStreamExcludingSource(NSString *title, NSString *artist, NSString *album,
                                           NSString *isrc, NSInteger durationSeconds,
                                           NSInteger quality, NSString *skipSource,
                                           void (^done)(SGExternalStream *_Nullable stream,
                                                        NSString *_Nullable error)) {
    SGExternalFetchStreamForTrack(nil, title, artist, album, isrc, durationSeconds, quality,
        skipSource, done);
}

void SGExternalFetchStream(NSString *title, NSString *artist, NSString *album, NSString *isrc,
                           NSInteger durationSeconds, NSInteger quality,
                           void (^done)(SGExternalStream *_Nullable stream,
                                        NSString *_Nullable error)) {
    SGExternalFetchStreamForTrack(nil, title, artist, album, isrc, durationSeconds, quality,
        nil, done);
}
