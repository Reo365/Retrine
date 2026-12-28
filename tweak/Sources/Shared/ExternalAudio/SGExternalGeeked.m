#import "SGExternalGeeked.h"
#import "ExternalAudio.h"
#import "SGExternalAudioInternal.h"
#import "SGExternalTurnstile.h"
#import "Core/SGCore.h"

// The V2 endpoint is metadata-driven: it takes what the song is called and answers with playback items
// whose sources it picked itself. The names Spotify keeps differ from the catalogs behind the server,
// so the client walks a ladder of name variants and one of qualities, and takes the first playable item.
static const NSUInteger kMaxAttempts = 8;
static const NSTimeInterval kDeadline = 30;

static NSString *SGServerPath(NSString *path) {
    NSString *base = SGExternalAudioServerBase();
    return [base hasSuffix:@"/"] ? [base stringByAppendingString:path] : [base stringByAppendingFormat:@"/%@", path];
}

static NSString *SGTrimmed(NSString *s) {
    NSString *out = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return out.length ? out : nil;
}

// The title without the parenthesised and bracketed tails that catalogs spell differently.
static NSString *SGBareTitle(NSString *s) {
    NSString *out = s;
    for (NSInteger guard = 0; guard < 4; guard++) {
        NSRange open = [out rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"(["]
                                            options:NSBackwardsSearch];
        NSRange close = open.location == NSNotFound ? NSMakeRange(NSNotFound, 0)
            : [out rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@")]"]
                                   options:NSBackwardsSearch];
        if (open.location == NSNotFound || close.location == NSNotFound || close.location < open.location) break;
        out = [out substringToIndex:open.location];
    }
    return SGTrimmed(out) ?: s;
}

// The first credited artist only.
static NSString *SGLeadArtist(NSString *s) {
    NSRange cut = [s rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@",/&"]];
    if (cut.location != NSNotFound) s = [s substringToIndex:cut.location];
    NSString *folded = [s lowercaseString];
    for (NSString *marker in @[@" feat.", @" ft.", @" featuring", @" with", @" x "]) {
        NSRange at = [folded rangeOfString:marker];
        if (at.location != NSNotFound && at.location > 0) s = [s substringToIndex:at.location];
    }
    return SGTrimmed(s) ?: s;
}

// What the server is asked with, best first: what Spotify says, the same without the tails, and both
// diacritic-folded.
static NSArray<NSDictionary<NSString *, NSString *> *> *SGExternalCandidates(NSString *title, NSString *artist,
                                                                             NSString *album, NSString *isrc) {
    NSMutableArray *candidates = [NSMutableArray array];
    NSString *albumValue = SGTrimmed(album ?: @"") ?: @"";
    NSString *isrcValue = SGTrimmed(isrc ?: @"") ?: @"";
    void (^add)(NSString *, NSString *) = ^(NSString *t, NSString *a) {
        NSString *track = SGTrimmed(t ?: @"");
        NSString *name = SGTrimmed(a ?: @"") ?: @"";
        if (track.length)
            [candidates addObject:@{@"track": track, @"artist": name, @"album": albumValue, @"isrc": isrcValue}];
    };
    add(title, artist);
    add(SGBareTitle(title), SGLeadArtist(artist ?: @""));
    NSString *fold = [[SGBareTitle(title) stringByFoldingWithOptions:NSDiacriticInsensitiveSearch | NSCaseInsensitiveSearch
                                                             locale:nil]
        stringByFoldingWithOptions:NSDiacriticInsensitiveSearch | NSCaseInsensitiveSearch locale:nil];
    add(fold, [SGLeadArtist(artist ?: @"") stringByFoldingWithOptions:NSDiacriticInsensitiveSearch
                                                              locale:nil]);
    return candidates;
}

// The qualities of one pass: Atmos first when the listener asked for it — the server answers with what
// the song has, so the ladder also stands in for the Atmos string of the day.
static NSArray<NSString *> *SGExternalQualities(void) {
    switch (SGInt(SGKeyExternalAudioQuality, 0)) {
        case 1: return @[@"HI_RES_LOSSLESS", @"LOSSLESS", @"HIGH"];
        case 2: return @[@"LOSSLESS", @"HIGH"];
        default: return @[@"DOLBY_ATMOS", @"DOLBY_ATMOS_EAC3_HIGH", @"HI_RES_LOSSLESS", @"LOSSLESS", @"HIGH"];
    }
}

static NSURL *SGExternalRequestURL(NSDictionary<NSString *, NSString *> *candidate, NSInteger durationSeconds,
                                   NSString *quality) {
    NSURLComponents *components = [NSURLComponents componentsWithString:SGServerPath(@"api/v2/track/") ?: @""];
    if (!components.URL) return nil;
    NSMutableArray *items = [NSMutableArray array];
    void (^item)(NSString *, NSString *) = ^(NSString *name, NSString *value) {
        if (value.length) [items addObject:[NSURLQueryItem queryItemWithName:name value:value]];
    };
    item(@"track", candidate[@"track"]);
    item(@"artist", candidate[@"artist"]);
    item(@"album", candidate[@"album"]);
    item(@"isrc", candidate[@"isrc"]);
    if (durationSeconds > 0) item(@"duration", [NSString stringWithFormat:@"%ld", (long)durationSeconds]);
    item(@"intent", @"stream");
    item(@"quality", quality);
    components.queryItems = items;
    return components.URL;
}

// The first item the response offers that names an address. Direct audio wins; a manifest still plays.
static NSDictionary *SGExternalPlayableItem(NSArray *playback) {
    NSDictionary *manifest = nil;
    for (NSDictionary *item in playback) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *url = item[@"url"];
        if (![url isKindOfClass:NSString.class] || !url.length) continue;
        NSString *kind = [item[@"kind"] isKindOfClass:NSString.class] ? item[@"kind"] : @"";
        if ([kind caseInsensitiveCompare:@"audio"] == NSOrderedSame) return item;
        if (!manifest) manifest = item;
    }
    return manifest;
}

@implementation SGExternalGeekedRequest
@end

void SGExternalFetchStream(NSString *title, NSString *artist, NSString *album, NSString *isrc,
                           NSInteger durationSeconds, void (^done)(SGExternalStream *, NSString *)) {
    SGExternalGeekedRequest *request = [SGExternalGeekedRequest new];
    request.title = title;
    request.artist = artist;
    request.album = album;
    request.isrc = isrc;
    request.durationSeconds = durationSeconds;
    SGExternalGeekedFetch(request, done);
}

void SGExternalGeekedFetch(SGExternalGeekedRequest *request,
                           void (^done)(SGExternalStream *, NSString *)) {
    NSArray<NSDictionary<NSString *, NSString *> *> *candidates = SGExternalCandidates(
        request.title, request.artist, request.album, request.isrc);
    if (!candidates.count) { done(nil, @"the track has no name to ask with"); return; }
    NSArray<NSString *> *qualities = SGExternalQualities();
    double deadline = NSDate.date.timeIntervalSince1970 + kDeadline;
    __block BOOL refreshed = NO;
    __block void (^attempt)(NSUInteger, NSUInteger, NSString *);

    attempt = ^(NSUInteger c, NSUInteger q, NSString *jwt) {
        if (NSDate.date.timeIntervalSince1970 > deadline || c >= candidates.count || c >= kMaxAttempts) {
            attempt = nil;
            done(nil, @"the server offered nothing playable");
            return;
        }
        if (q >= qualities.count) { attempt(c + 1, 0, jwt); return; }
        NSDictionary *candidate = candidates[c];
        NSString *quality = qualities[q];
        NSURL *url = SGExternalRequestURL(candidate, request.durationSeconds, quality);
        if (!url) { attempt = nil; done(nil, @"the server address does not parse"); return; }
        NSMutableURLRequest *fetch = [[NSMutableURLRequest alloc] initWithURL:url
            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
        [fetch setValue:@"application/json" forHTTPHeaderField:@"Accept"];
        [fetch setValue:SGExternalAudioOrigin() forHTTPHeaderField:@"Origin"];
        [fetch setValue:[NSString stringWithFormat:@"Bearer %@", SGExternalAudioAPIToken]
            forHTTPHeaderField:@"Authorization"];
        [fetch setValue:jwt forHTTPHeaderField:@"X-Turnstile-JWT"];
        [fetch setValue:SGExternalAudioUserAgent() forHTTPHeaderField:@"User-Agent"];
        [[NSURLSession.sharedSession dataTaskWithRequest:fetch
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
                NSInteger status = ((NSHTTPURLResponse *)response).statusCode ?: -1;
                if (status == 401 || status == 428) {
                    SGLog(@"external: the gate asked again (%ld)", (long)status);
                    if (!refreshed) {
                        refreshed = YES;
                        SGExternalTurnstileJWT(YES, ^(NSString *fresh, NSString *error) {
                            if (fresh) attempt(c, q, fresh);
                            else { attempt = nil; done(nil, error); }
                        });
                        return;
                    }
                }
                if (status != 200 || !data.length) {
                    SGLog(@"external: %@ answered %ld for %@", quality, (long)status, candidate[@"track"]);
                    if (status != 401 && status != 428) attempt(c, q + 1, jwt);
                    else { attempt = nil; done(nil, @"the gate refused the request"); }
                    return;
                }
                NSDictionary *parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                NSDictionary *root = [parsed isKindOfClass:NSDictionary.class] ? (parsed[@"data"] ?: parsed) : nil;
                NSDictionary *track = [root isKindOfClass:NSDictionary.class] ? (root[@"track"] ?: @{}) : @{};
                NSDictionary *item = SGExternalPlayableItem(root[@"playback"] ?: @[]);
                NSURL *media = [NSURL URLWithString:[item isKindOfClass:NSDictionary.class]
                                    ? (item[@"url"] ?: @"") : @""];
                if (![media.scheme.lowercaseString isEqualToString:@"https"]
                    && ![media.scheme.lowercaseString isEqualToString:@"http"]) {
                    SGLog(@"external: %@ returned no address", quality);
                    attempt(c, q + 1, jwt);
                    return;
                }
                NSInteger durationMs = [track[@"duration_ms"] isKindOfClass:NSNumber.class]
                    ? [track[@"duration_ms"] integerValue] : 0;
                if (request.durationSeconds > 0 && durationMs > 0
                    && labs(durationMs - request.durationSeconds * 1000) > 5000)
                    SGLog(@"external: the server's song runs %.1f s from Spotify's",
                        (durationMs - request.durationSeconds * 1000) / 1000.0);
                SGExternalStream *stream = [SGExternalStream new];
                stream.url = media;
                stream.kind = [item[@"kind"] isKindOfClass:NSString.class] ? item[@"kind"] : @"audio";
                stream.delivery = [item[@"delivery"] isKindOfClass:NSString.class] ? item[@"delivery"] : @"direct";
                stream.quality = [item[@"quality"] isKindOfClass:NSString.class] ? item[@"quality"] : quality;
                stream.title = [track[@"title"] isKindOfClass:NSString.class] && [track[@"title"] length]
                    ? track[@"title"] : candidate[@"track"];
                stream.durationMs = durationMs;
                stream.codec = [item[@"codec"] isKindOfClass:NSString.class] ? item[@"codec"] : nil;
                stream.encryption = [item[@"encryption"] isKindOfClass:NSDictionary.class] ? item[@"encryption"] : nil;
                attempt = nil;
                done(stream, nil);
            }] resume];
    };
    SGExternalTurnstileJWT(NO, ^(NSString *jwt, NSString *error) {
        if (!jwt) { done(nil, error); return; }
        attempt(0, 0, jwt);
    });
}
