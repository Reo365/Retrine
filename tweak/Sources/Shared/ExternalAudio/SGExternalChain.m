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

void SGExternalFetchStreamExcludingSource(NSString *title, NSString *artist, NSString *album,
                                           NSString *isrc, NSInteger durationSeconds,
                                           NSInteger quality, NSString *skipSource,
                                           void (^done)(SGExternalStream *_Nullable stream,
                                                        NSString *_Nullable error)) {
    NSArray<NSString *> *order = SGExternalSourceOrder();
    if (skipSource.length && order.count > 1) {
        NSMutableArray<NSString *> *filtered = [order mutableCopy];
        [filtered removeObject:skipSource];
        if (filtered.count) order = filtered;
    }
    SGExternalChainRun(order, 0, SGExternalLadder(), 0, title, artist, album, isrc,
        durationSeconds, [NSMutableDictionary new], done);
}

void SGExternalFetchStream(NSString *title, NSString *artist, NSString *album, NSString *isrc,
                           NSInteger durationSeconds, NSInteger quality,
                           void (^done)(SGExternalStream *_Nullable stream,
                                        NSString *_Nullable error)) {
    SGExternalFetchStreamExcludingSource(title, artist, album, isrc, durationSeconds, quality,
        nil, done);
}
