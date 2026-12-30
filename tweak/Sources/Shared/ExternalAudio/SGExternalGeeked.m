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

static void SGExternalComplete(void (^done)(SGExternalStream *, NSString *),
                               SGExternalStream *stream, NSString *error) {
    dispatch_async(dispatch_get_main_queue(), ^{
        done(stream, error);
    });
}

static NSString *SGExternalResponseMessage(NSData *data) {
    if (!data.length) return nil;
    id body = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![body isKindOfClass:NSDictionary.class]) return nil;
    for (NSString *key in @[@"detail", @"message", @"error"]) {
        id value = body[key];
        if ([value isKindOfClass:NSString.class] && [value length]) return value;
    }
    return nil;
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
// the song has, so the ladder also stands in for the Atmos string of the day. Only lossless tiers are
// requested; Spotify's lossy levels are never worth fetching from the server.
static NSArray<NSString *> *SGExternalQualities(NSInteger quality) {
    switch (quality) {
        case SGExternalAudioQualityHigh:
            return @[@"DOLBY_ATMOS_EAC3_HIGH", @"HIGH", @"LOSSLESS"];
        case SGExternalAudioQualityHiResLossless:
            return @[@"HI_RES_LOSSLESS", @"LOSSLESS"];
        case SGExternalAudioQualityLossless:
            return @[@"LOSSLESS"];
        default:
            return @[@"DOLBY_ATMOS", @"DOLBY_ATMOS_EAC3_HIGH", @"HI_RES_LOSSLESS", @"LOSSLESS"];
    }
}

// The server may still answer with a lossy item when it has no lossless one. Those are worse than
// Spotify's own stream, so they are skipped rather than played.
static BOOL SGExternalQualityBelowSpotify(NSString *quality) {
    for (NSString *low in @[@"HIGH", @"MEDIUM", @"LOW", @"NORMAL"]) {
        if ([quality caseInsensitiveCompare:low] == NSOrderedSame) return YES;
    }
    return NO;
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

// The coordinator downloads a single media file, so a manifest is not a playable item here.
static NSDictionary *SGExternalPlayableItem(NSArray *playback) {
    for (NSDictionary *item in playback) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        NSString *url = item[@"url"];
        if (![url isKindOfClass:NSString.class] || !url.length) continue;
        NSString *kind = [item[@"kind"] isKindOfClass:NSString.class] ? item[@"kind"] : @"";
        if ([kind caseInsensitiveCompare:@"manifest"] == NSOrderedSame) continue;
        if (kind.length && [kind caseInsensitiveCompare:@"audio"] != NSOrderedSame) continue;
        NSString *delivery = [item[@"delivery"] isKindOfClass:NSString.class] ? item[@"delivery"] : @"";
        if (delivery.length && [delivery caseInsensitiveCompare:@"direct"] != NSOrderedSame) continue;
        return item;
    }
    return nil;
}

@implementation SGExternalGeekedRequest
@end

// The chain (SGExternalChain.m) walks the quality ladder itself and asks each source
// for one rung at a time; this client answers the rung it is given, walking its name
// candidates under that one quality. `SGExternalGeekedFetch` keeps the whole-ladder
// shape for callers that own the ladder.
static void SGExternalGeekedRun(SGExternalGeekedRequest *request,
                                NSArray<NSString *> *qualities,
                                void (^done)(SGExternalStream *, NSString *)) {
    NSArray<NSDictionary<NSString *, NSString *> *> *candidates = SGExternalCandidates(
        request.title, request.artist, request.album, request.isrc);
    if (!candidates.count) {
        SGExternalComplete(done, nil, @"the track has no name to ask with");
        return;
    }
    // The High rung exists for the 320 tier: its answer is lossy on purpose and is
    // taken, where every other rung keeps the below-Spotify guard.
    BOOL highRung = qualities.count == 1 && [qualities.firstObject isEqualToString:@"HIGH"];
    NSUInteger epoch = SGExternalAudioFetchEpoch();
    SGExternalAudioSetStatus(@"Track API: resolving current track");
    double deadline = NSDate.date.timeIntervalSince1970 + kDeadline;
    __block BOOL refreshed = NO;
    __block void (^attempt)(NSUInteger, NSUInteger, NSString *);

    attempt = ^(NSUInteger c, NSUInteger q, NSString *jwt) {
        if (epoch != SGExternalAudioFetchEpoch()) {
            SGExternalComplete(done, nil, @"superseded");
            attempt = nil;
            return;
        }
        if (NSDate.date.timeIntervalSince1970 > deadline || c >= candidates.count || c >= kMaxAttempts) {
            SGExternalComplete(done, nil, @"the server offered nothing playable");
            attempt = nil;
            return;
        }
        if (q >= qualities.count) { attempt(c + 1, 0, jwt); return; }
        NSDictionary *candidate = candidates[c];
        NSString *quality = qualities[q];
        if (SGExternalQualityBelowSpotify(quality)
            && !(highRung && [quality isEqualToString:@"HIGH"])) {
            SGLog(@"external: skipping lossy %@ below Spotify", quality);
            attempt(c, q + 1, jwt);
            return;
        }
        SGLog(@"external: asking %@ for %@", quality, candidate[@"track"]);
        NSURL *url = SGExternalRequestURL(candidate, request.durationSeconds, quality);
        if (!url) {
            SGExternalComplete(done, nil, @"the server address does not parse");
            attempt = nil;
            return;
        }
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
                            else {
                                SGExternalComplete(done, nil, error);
                                attempt = nil;
                            }
                        });
                        return;
                    }
                }
                if (status != 200 || !data.length) {
                    NSString *detail = SGExternalResponseMessage(data) ?: err.localizedDescription;
                    SGExternalAudioSetStatus([NSString stringWithFormat:@"Track API: HTTP %ld (%@)",
                        (long)status, detail ?: @"no response detail"]);
                    SGLog(@"external: %@ answered %ld for %@ (%@)", quality, (long)status,
                        candidate[@"track"], detail ?: @"no response detail");
                    if (status != 401 && status != 428) attempt(c, q + 1, jwt);
                    else {
                        SGExternalComplete(done, nil, [NSString stringWithFormat:
                            @"the gate refused the request (%ld, %@)", (long)status,
                            detail ?: @"no response detail"]);
                        attempt = nil;
                    }
                    return;
                }
                NSDictionary *parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                NSDictionary *root = [parsed isKindOfClass:NSDictionary.class] ? (parsed[@"data"] ?: parsed) : nil;
                NSDictionary *track = [root isKindOfClass:NSDictionary.class] ? (root[@"track"] ?: @{}) : @{};
                NSArray *playback = root[@"playback"];
                if ([playback isKindOfClass:NSArray.class]) {
                    NSUInteger index = 0;
                    for (NSDictionary *it in playback) {
                        if (![it isKindOfClass:NSDictionary.class]) { index++; continue; }
                        NSString *kind = [it[@"kind"] isKindOfClass:NSString.class] ? it[@"kind"] : @"-";
                        NSString *delivery = [it[@"delivery"] isKindOfClass:NSString.class] ? it[@"delivery"] : @"-";
                        NSString *q = [it[@"quality"] isKindOfClass:NSString.class] ? it[@"quality"] : @"-";
                        NSString *codec = [it[@"codec"] isKindOfClass:NSString.class] ? it[@"codec"] : @"-";
                        NSDictionary *sealed = [it[@"encryption"] isKindOfClass:NSDictionary.class] ? it[@"encryption"] : nil;
                        NSString *url = [it[@"url"] isKindOfClass:NSString.class] ? it[@"url"] : @"";
                        NSURL *u = [NSURL URLWithString:url];
                        SGLog(@"external: item %lu: kind %@ delivery %@ quality %@ codec %@ sealed %d keys %@ host %@",
                            (unsigned long)index, kind, delivery, q, codec, sealed != nil,
                            sealed ? [sealed.allKeys componentsJoinedByString:@","] : @"-",
                            u.host ?: @"-");
                        index++;
                    }
                }
                NSDictionary *item = SGExternalPlayableItem(root[@"playback"] ?: @[]);
                NSURL *media = [NSURL URLWithString:[item isKindOfClass:NSDictionary.class]
                                    ? (item[@"url"] ?: @"") : @""];
                if (![media.scheme.lowercaseString isEqualToString:@"https"]
                    && ![media.scheme.lowercaseString isEqualToString:@"http"]) {
                    SGExternalAudioSetStatus([NSString stringWithFormat:
                        @"Track API: %@ had no direct audio item", quality]);
                    SGLog(@"external: %@ returned no direct audio item", quality);
                    attempt(c, q + 1, jwt);
                    return;
                }
                NSInteger durationMs = [track[@"duration_ms"] isKindOfClass:NSNumber.class]
                    ? [track[@"duration_ms"] integerValue] : 0;
                SGExternalStream *stream = [SGExternalStream new];
                stream.url = media;
                stream.kind = [item[@"kind"] isKindOfClass:NSString.class] ? item[@"kind"] : @"audio";
                stream.delivery = [item[@"delivery"] isKindOfClass:NSString.class] ? item[@"delivery"] : @"direct";
                stream.quality = [item[@"quality"] isKindOfClass:NSString.class] ? item[@"quality"] : quality;
                if (SGExternalQualityBelowSpotify(stream.quality)
                    && !(highRung && [stream.quality isEqualToString:@"HIGH"])) {
                    SGExternalAudioSetStatus([NSString stringWithFormat:
                        @"Track API: %@ is below Spotify quality", stream.quality]);
                    SGLog(@"external: %@ answered with lossy %@ below Spotify; skipping", quality,
                        stream.quality);
                    attempt(c, q + 1, jwt);
                    return;
                }
                stream.title = [track[@"title"] isKindOfClass:NSString.class] && [track[@"title"] length]
                    ? track[@"title"] : candidate[@"track"];
                stream.durationMs = durationMs;
                stream.codec = [item[@"codec"] isKindOfClass:NSString.class] ? item[@"codec"] : nil;
                stream.encryption = [item[@"encryption"] isKindOfClass:NSDictionary.class] ? item[@"encryption"] : nil;
                if (![stream.quality isEqualToString:quality])
                    SGLog(@"external: %@ answered with %@ instead", quality, stream.quality);
                SGExternalAudioSetStatus([NSString stringWithFormat:
                    @"Track API: resolved %@ (%@)", stream.quality, stream.delivery]);
                SGExternalComplete(done, stream, nil);
                attempt = nil;
            }] resume];
    };
    SGExternalTurnstileJWT(NO, ^(NSString *jwt, NSString *error) {
        if (!jwt) {
            SGExternalComplete(done, nil, error);
            return;
        }
        attempt(0, 0, jwt);
    });
}

void SGExternalGeekedFetch(SGExternalGeekedRequest *request,
                           void (^done)(SGExternalStream *, NSString *)) {
    SGExternalGeekedRun(request, SGExternalQualities(request.quality), done);
}

void SGExternalGeekedFetchTier(SGExternalGeekedRequest *request, NSString *tier,
                               void (^done)(SGExternalStream *, NSString *)) {
    SGExternalGeekedRun(request, tier.length ? @[tier] : @[], done);
}
