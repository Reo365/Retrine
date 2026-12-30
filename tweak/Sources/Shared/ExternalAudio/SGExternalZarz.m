// The zarz client: match candidates and the quality ladder of the official extension
// runtime, played against the community gateway. The tiers are Tidal's (FLAC through
// the playbackinfo shape, Atmos through the trackManifests shape whose MPD is
// downloaded and joined into one file) and, behind them, Qobuz's lossless tiers. The
// shapes are the official extensions'; the session and the signing stay in
// SGExternalZarzSession, and nothing here reads or writes the geeked path's state.
#import "SGExternalZarz.h"
#import "SGExternalZarzInternal.h"
#import "SGExternalAudioInternal.h"
#import "Core/SGCore.h"

// The whole fetch — resolve, tickets, the ladder, an Atmos assembly — runs under one
// deadline, and the ladder stops the moment it is spent. Both providers are asked at
// once (a race, not a sequence), so a stalling Tidal never delays the Qobuz answer.
static const NSTimeInterval kZarzFetchDeadline = 150;
static const NSUInteger kZarzSearchLimit = 10;
static const NSUInteger kZarzSegmentConcurrency = 6;

@implementation SGExternalZarzRequest
@end

static void SGZarzStatus(NSString *text) {
    SGExternalAudioSetStatus([NSString stringWithFormat:@"Zarz: %@", text]);
}

#pragma mark Files

static NSString *SGZarzAssemblyDirectory(void) {
    NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ExternalAudio"];
    NSString *dir = [root stringByAppendingPathComponent:@"zarz"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir
        withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

// Assembled Atmos files from earlier sessions leave with their directory's age.
static void SGZarzSweepOldFiles(void) {
    NSString *dir = SGZarzAssemblyDirectory();
    NSError *error = nil;
    for (NSURL *file in [NSFileManager.defaultManager
            contentsOfDirectoryAtURL:[NSURL fileURLWithPath:dir]
            includingPropertiesForKeys:@[NSURLContentModificationDateKey]
            options:0 error:&error]) {
        NSDate *modified = nil;
        [file getResourceValue:&modified forKey:NSURLContentModificationDateKey error:nil];
        if (modified && [modified timeIntervalSinceDate:NSDate.date] < -2 * 3600)
            [NSFileManager.defaultManager removeItemAtURL:file error:nil];
    }
}

#pragma mark Names

// The title without the parenthesised and bracketed tails that catalogs spell
// differently, and the first credited artist — the same shapes the geeked ladder
// asks with, written here so the two clients stay decoupled.
static NSString *SGZarzTrimmed(NSString *s) {
    NSString *out = [s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return out.length ? out : nil;
}

static NSString *SGZarzBareTitle(NSString *s) {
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
    return SGZarzTrimmed(out) ?: s;
}

static NSString *SGZarzLeadArtist(NSString *s) {
    NSRange cut = [s rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@",/&"]];
    if (cut.location != NSNotFound) s = [s substringToIndex:cut.location];
    NSString *folded = [s lowercaseString];
    for (NSString *marker in @[@" feat.", @" ft.", @" featuring", @" with", @" x "]) {
        NSRange at = [folded rangeOfString:marker];
        if (at.location != NSNotFound && at.location > 0) s = [s substringToIndex:at.location];
    }
    return SGZarzTrimmed(s) ?: s;
}

static NSString *SGZarzFold(NSString *s) {
    return [[s stringByFoldingWithOptions:NSDiacriticInsensitiveSearch | NSCaseInsensitiveSearch
                                   locale:nil] stringByTrimmingCharactersInSet:
        NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// What the catalogs are asked with, best first: what Spotify says, the same without
// the tails, and both diacritic-folded.
static NSArray<NSString *> *SGZarzCandidates(NSString *title, NSString *artist) {
    NSMutableArray *candidates = [NSMutableArray array];
    void (^add)(NSString *) = ^(NSString *candidate) {
        NSString *query = SGZarzTrimmed(candidate);
        if (query.length && ![candidates containsObject:query])
            [candidates addObject:query];
    };
    NSString *lead = SGZarzLeadArtist(artist ?: @"");
    add([NSString stringWithFormat:@"%@ %@", title ?: @"", lead]);
    add([NSString stringWithFormat:@"%@ %@", SGZarzBareTitle(title ?: @""), lead]);
    add([NSString stringWithFormat:@"%@ %@", SGZarzFold(SGZarzBareTitle(title ?: @"")),
        SGZarzFold(lead)]);
    return candidates;
}

// Catalog titles may keep the edition in a separate `version` field (a remix or
// live take), which is part of what the track is called when matching.
static NSString *SGZarzDisplayTitle(NSString *title, NSString *version) {
    title = title ?: @"";
    version = SGZarzTrimmed(version ?: @"");
    if (!title.length || !version.length) return title;
    NSString *lowerTitle = title.lowercaseString, *lowerVersion = version.lowercaseString;
    if ([lowerTitle containsString:[NSString stringWithFormat:@"(%@)", lowerVersion]]
        || [lowerTitle containsString:[NSString stringWithFormat:@"[%@]", lowerVersion]]
        || [lowerTitle containsString:[NSString stringWithFormat:@" - %@", lowerVersion]]
        || [lowerTitle isEqualToString:lowerVersion]) return title;
    return [NSString stringWithFormat:@"%@ (%@)", title, version];
}

static BOOL SGZarzTitleMatches(NSString *wanted, NSString *found) {
    NSString *a = SGZarzFold(wanted ?: @"");
    NSString *b = SGZarzFold(found ?: @"");
    if (!a.length || !b.length) return YES;
    return [a isEqualToString:b] || [b containsString:a] || [a containsString:b];
}

static BOOL SGZarzDurationMatches(NSInteger expectedSeconds, NSInteger foundSeconds) {
    if (expectedSeconds <= 0 || foundSeconds <= 0) return YES;
    return labs(expectedSeconds - foundSeconds) <= 10;
}

#pragma mark Helpers

static NSString *SGZarzString(id value) {
    return [value isKindOfClass:NSString.class] ? value
        : ([value isKindOfClass:NSNumber.class] ? [value stringValue] : nil);
}

static NSString *SGZarzJSONText(NSData *data) {
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static NSString *SGZarzURLEntityDecode(NSString *text) {
    NSDictionary *entities = @{@"&amp;": @"&", @"&lt;": @"<", @"&gt;": @">",
                               @"&quot;": @"\"", @"&apos;": @"'", @"&#39;": @"'"};
    NSString *out = text;
    for (NSString *entity in entities)
        out = [out stringByReplacingOccurrencesOfString:entity withString:entities[entity]];
    return out;
}

// A Tidal manifest URL may name its segments relative to itself.
static NSURL *SGZarzResolveURL(NSString *text, NSURL *_Nullable base) {
    NSString *value = SGZarzURLEntityDecode(SGZarzTrimmed(text) ?: @"");
    if (!value.length) return nil;
    NSURL *url = [NSURL URLWithString:value];
    if (url && url.scheme) return url;
    return base ? [NSURL URLWithString:value relativeToURL:base] : url;
}

#pragma mark Manifest parsing

@implementation SGZarzManifestParts
@end

NSString *SGZarzMPDAttribute(NSString *mpd, NSString *attribute) {
    NSRegularExpression *regex = [NSRegularExpression
        regularExpressionWithPattern:[NSString stringWithFormat:@"%@=\"([^\"]+)\"", attribute]
        options:NSRegularExpressionCaseInsensitive error:nil];
    NSTextCheckingResult *match = [regex firstMatchInString:mpd options:0
        range:NSMakeRange(0, mpd.length)];
    if (!match) return nil;
    NSRange range = [match rangeAtIndex:1];
    if (range.location == NSNotFound || range.length == 0) return nil;
    return [mpd substringWithRange:range];
}

NSArray<NSNumber *> *SGZarzMPDSegmentRuns(NSString *mpd) {
    NSMutableArray<NSNumber *> *runs = [NSMutableArray new];
    NSRegularExpression *regex = [NSRegularExpression
        regularExpressionWithPattern:@"<S\\s+[^>]*d=\"(\\d+)\"(?:\\s+r=\"(-?\\d+)\")?[^>]*/?>"
        options:NSRegularExpressionCaseInsensitive error:nil];
    for (NSTextCheckingResult *match in [regex matchesInString:mpd options:0
        range:NSMakeRange(0, mpd.length)]) {
        // The repeat count is optional: a bare <S d="..."/> — most of a real Tidal
        // Atmos timeline — matches with an NSNotFound second range, and reaching for
        // that range threw the app out. A missing run means one segment.
        NSRange repeatRange = [match rangeAtIndex:2];
        NSInteger repeat = repeatRange.location == NSNotFound || repeatRange.length == 0
            ? 0 : [SGZarzString([mpd substringWithRange:repeatRange]) integerValue];
        [runs addObject:@(MAX(0, repeat) + 1)];
    }
    return runs;
}

void SGZarzParseManifest(NSString *text, NSURL *_Nullable manifestURL,
                         SGZarzManifestParts *_Nullable *_Nullable parts,
                         NSURL *_Nullable *_Nullable directURL,
                         NSString *_Nullable *_Nullable codec,
                         NSString *_Nullable *_Nullable error) {
    // The manifest is the gateway's and the catalog's answer, not ours to trust: a
    // shape the reader did not expect may not take the app down with it.
    @try {
    text = SGZarzTrimmed(text) ?: @"";
    if ([text hasPrefix:@"{"]) {
        NSDictionary *bts = [NSJSONSerialization JSONObjectWithData:
            [text dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if (![bts isKindOfClass:NSDictionary.class]) bts = nil;
        NSString *url = SGZarzString([bts[@"urls"] isKindOfClass:NSArray.class]
            ? ((NSArray *)bts[@"urls"]).firstObject : nil);
        if (!url.length) {
            if (error) *error = @"the manifest carried no direct URL";
            return;
        }
        if (directURL) *directURL = SGZarzResolveURL(url, manifestURL);
        if (codec) {
            NSString *mimeType = (SGZarzString(bts[@"mimeType"]) ?: @"").lowercaseString;
            NSString *codecs = (SGZarzString(bts[@"codecs"]) ?: @"").lowercaseString;
            *codec = [mimeType containsString:@"flac"] || [codecs containsString:@"flac"]
                ? @"flac" : ([codecs length] ? codecs : @"flac");
        }
        return;
    }
    NSString *initialization = SGZarzMPDAttribute(text, @"initialization");
    NSString *media = SGZarzMPDAttribute(text, @"media");
    NSArray<NSNumber *> *runs = SGZarzMPDSegmentRuns(text);
    if (!initialization.length || !media.length || !runs.count) {
        if (error) *error = @"the MPD named neither an init nor its segments";
        return;
    }
    NSURL *initURL = SGZarzResolveURL(initialization, manifestURL);
    if (!initURL) {
        if (error) *error = @"the MPD named no reachable initialization";
        return;
    }
    NSMutableArray<NSURL *> *mediaURLs = [NSMutableArray new];
    // The official reader flattens every <S> run into one 1-based sequence,
    // replacing every $Number$ occurrence in the media template.
    NSInteger number = 0;
    for (NSNumber *run in runs) {
        for (NSInteger i = 0; i < run.integerValue; i++) {
            number++;
            NSString *template = [media stringByReplacingOccurrencesOfString:@"$Number$"
                withString:[NSString stringWithFormat:@"%ld", (long)number]];
            NSURL *url = SGZarzResolveURL(template, manifestURL);
            if (url) [mediaURLs addObject:url];
        }
    }
    if (!mediaURLs.count) {
        if (error) *error = @"the MPD named no reachable segments";
        return;
    }
    SGZarzManifestParts *result = [SGZarzManifestParts new];
    result.initializationURL = initURL;
    result.mediaURLs = mediaURLs;
    result.sampleRate = [SGZarzString(SGZarzMPDAttribute(text, @"audioSamplingRate")) integerValue];
    if (parts) *parts = result;
    }
    @catch (NSException *exception) {
        if (parts) *parts = nil;
        if (directURL) *directURL = nil;
        if (codec) *codec = nil;
        if (error) *error = [NSString stringWithFormat:@"the manifest did not parse (%@)",
            exception.reason ?: exception.name];
    }
}

// One assembly walk's own state: which segments are out, what came back, and where
// the joined file lands. The walk runs through this object, so a completion holds the
// walk and never a block that holds it back.
@interface SGZarzAssemblyWalk : NSObject
@property (nonatomic, strong) NSMutableArray *pieces;
@property (nonatomic, copy) NSArray<NSURL *> *urls;
@property (nonatomic, copy) NSString *destPath;
@property (nonatomic, copy) void (^done)(NSURL *_Nullable file, NSString *_Nullable error);
@property (nonatomic) BOOL failed;
@property (nonatomic, copy) NSString *failure;
@property (nonatomic) NSUInteger started;
@property (nonatomic) NSInteger inFlight;
- (void)pump;
@end

@implementation SGZarzAssemblyWalk
- (void)pump {
    for (;;) {
        NSURL *url = nil;
        NSUInteger index = 0;
        @synchronized (self) {
            if (self.failed || self.started >= self.urls.count
                || self.inFlight >= (NSInteger)kZarzSegmentConcurrency) break;
            index = self.started++;
            self.inFlight++;
            url = self.urls[index];
        }
        NSMutableURLRequest *request = [[NSMutableURLRequest alloc] initWithURL:url
            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
        [request setValue:[NSString stringWithFormat:@"%@/%@", SGZarzClientName,
            SGZarzTidalAppVersion] forHTTPHeaderField:@"User-Agent"];
        SGZarzAssemblyWalk *walk = self;
        [[SGZarzURLSession() dataTaskWithRequest:request
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                NSInteger status = ((NSHTTPURLResponse *)response).statusCode ?: -1;
                @synchronized (walk) {
                    if (status == 200 && data.length) walk.pieces[index] = data;
                    else if (!walk.failed) {
                        walk.failed = YES;
                        walk.failure = [NSString stringWithFormat:
                            @"segment %lu answered %ld", (unsigned long)index, (long)status];
                    }
                    walk.inFlight--;
                }
                [walk pump];
            }] resume];
    }
    BOOL finishNow = NO;
    @synchronized (self) {
        finishNow = (self.failed || self.started >= self.urls.count) && self.inFlight == 0;
    }
    if (finishNow) [self finish];
}

- (void)finish {
    if (self.failed) {
        self.done(nil, self.failure ?: @"a segment failed");
        return;
    }
    // The last segment's answer pays for the join, off the session's queue.
    SGZarzAssemblyWalk *walk = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableData *joined = [NSMutableData data];
        for (id piece in walk.pieces)
            if ([piece isKindOfClass:NSData.class]) [joined appendData:(NSData *)piece];
        if (joined.length < 4096) {
            walk.done(nil, @"the joined Atmos file came out empty");
            return;
        }
        [NSFileManager.defaultManager removeItemAtPath:walk.destPath error:nil];
        NSError *writeError = nil;
        if (![joined writeToFile:walk.destPath options:NSDataWritingAtomic error:&writeError]) {
            walk.done(nil, [NSString stringWithFormat:@"the Atmos file did not write (%@)",
                writeError.localizedDescription ?: @"?"]);
            return;
        }
        SGZarzStatus([NSString stringWithFormat:@"Atmos joined (%lu segments, %lu bytes)",
            (unsigned long)(walk.urls.count - 1), (unsigned long)joined.length]);
        walk.done([NSURL fileURLWithPath:walk.destPath], nil);
    });
}
@end

// One ordered fetch of a manifest's parts: the init first, then the numbered media
// segments, a few wide, joined in manifest order into a single fragmented MP4. The
// walk never blocks: each finished segment starts the next one, so a caller's queue —
// the session's own serial callback queue among them — stays free. (A semaphore here
// waited on the very queue its completions needed, and the whole assembly stalled.)
void SGZarzAssemble(SGZarzManifestParts *parts, NSString *destPath,
                    void (^done)(NSURL *_Nullable file, NSString *_Nullable error)) {
    NSMutableArray *pieces = [NSMutableArray new];
    for (NSUInteger i = 0; i < parts.mediaURLs.count + 1; i++)
        [pieces addObject:(id)NSNull.null];
    NSMutableArray<NSURL *> *urls = [NSMutableArray new];
    [urls addObject:parts.initializationURL];
    [urls addObjectsFromArray:parts.mediaURLs];
    SGZarzAssemblyWalk *walk = [SGZarzAssemblyWalk new];
    walk.pieces = pieces;
    walk.urls = urls;
    walk.destPath = destPath;
    walk.done = done;
    [walk pump];
}

#pragma mark Catalogs

// One catalog track, flattened to what the match needs.
@interface SGZarzCatalogTrack : NSObject
@property (nonatomic, copy) NSString *trackID, *isrc, *title, *artist;
@property (nonatomic) NSInteger durationSeconds;
@end
@implementation SGZarzCatalogTrack
@end

static NSArray<SGZarzCatalogTrack *> *SGZarzTidalTracks(NSDictionary *json) {
    NSMutableArray *tracks = [NSMutableArray new];
    NSArray *items = json[@"items"];
    if (![items isKindOfClass:NSArray.class]) {
        id container = json[@"tracks"];
        items = [container isKindOfClass:NSDictionary.class] ? container[@"items"] : nil;
    }
    for (NSDictionary *item in [items isKindOfClass:NSArray.class] ? items : @[]) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        SGZarzCatalogTrack *track = [SGZarzCatalogTrack new];
        track.trackID = SGZarzString(item[@"id"]);
        track.isrc = SGZarzString(item[@"isrc"]);
        NSString *rawTitle = SGZarzString(item[@"title"]) ?: SGZarzString(item[@"name"]);
        track.title = SGZarzDisplayTitle(rawTitle, SGZarzString(item[@"version"]));
        id artist = item[@"artist"];
        NSString *artistName = [artist isKindOfClass:NSDictionary.class]
            ? SGZarzString(artist[@"name"]) : SGZarzString(artist);
        if (!artistName.length && [item[@"artists"] isKindOfClass:NSArray.class]) {
            NSArray *artists = item[@"artists"];
            artistName = SGZarzString([artists.firstObject isKindOfClass:NSDictionary.class]
                ? artists.firstObject[@"name"] : nil);
        }
        track.artist = artistName;
        NSInteger duration = [SGZarzString(item[@"duration"]) integerValue];
        if (duration <= 0) duration = [SGZarzString(item[@"duration_ms"]) integerValue] / 1000;
        track.durationSeconds = duration;
        if (track.trackID.length) [tracks addObject:track];
    }
    return tracks;
}

static NSArray<SGZarzCatalogTrack *> *SGZarzQobuzTracks(NSDictionary *json) {
    NSMutableArray *tracks = [NSMutableArray new];
    id container = json[@"tracks"];
    NSArray *items = nil;
    if ([container isKindOfClass:NSArray.class]) items = container;
    else if ([container isKindOfClass:NSDictionary.class]) items = container[@"items"];
    for (NSDictionary *item in [items isKindOfClass:NSArray.class] ? items : @[]) {
        if (![item isKindOfClass:NSDictionary.class]) continue;
        SGZarzCatalogTrack *track = [SGZarzCatalogTrack new];
        track.trackID = SGZarzString(item[@"id"]);
        track.isrc = SGZarzString(item[@"isrc"]);
        track.title = SGZarzDisplayTitle(SGZarzString(item[@"title"]),
            SGZarzString(item[@"version"]));
        id performer = item[@"performer"];
        NSString *artistName = [performer isKindOfClass:NSDictionary.class]
            ? SGZarzString(performer[@"name"]) : nil;
        if (!artistName.length && [item[@"artists"] isKindOfClass:NSArray.class]) {
            NSArray *artists = item[@"artists"];
            artistName = SGZarzString([artists.firstObject isKindOfClass:NSDictionary.class]
                ? artists.firstObject[@"name"] : nil);
        }
        if (!artistName.length) {
            id album = item[@"album"];
            id albumArtist = [album isKindOfClass:NSDictionary.class] ? album[@"artist"] : nil;
            if ([albumArtist isKindOfClass:NSDictionary.class])
                artistName = SGZarzString(albumArtist[@"name"]);
        }
        track.artist = artistName;
        NSInteger duration = [SGZarzString(item[@"duration"]) integerValue];
        if (duration <= 0) duration = [SGZarzString(item[@"duration_ms"]) integerValue] / 1000;
        track.durationSeconds = duration;
        if (track.trackID.length) [tracks addObject:track];
    }
    return tracks;
}

// The catalog match: an ISRC hit with a plausible length wins, then a title and
// artist match at the same length.
static NSString *SGZarzMatchTrack(NSArray<SGZarzCatalogTrack *> *tracks, NSString *isrc,
                                  NSString *title, NSString *artist, NSInteger durationSeconds) {
    NSString *wantedISRC = (isrc ?: @"").uppercaseString;
    SGZarzCatalogTrack *identified = nil;
    for (SGZarzCatalogTrack *track in tracks) {
        if (!wantedISRC.length || !track.isrc.length ||
            ![track.isrc.uppercaseString isEqualToString:wantedISRC]) continue;
        if (SGZarzDurationMatches(durationSeconds, track.durationSeconds)) return track.trackID;
        if (!identified) identified = track;
    }
    if (identified) return identified.trackID;
    NSString *lead = SGZarzLeadArtist(artist ?: @"");
    for (SGZarzCatalogTrack *track in tracks) {
        if (!SGZarzTitleMatches(title, track.title)) continue;
        if (lead.length && track.artist.length &&
            ![SGZarzFold(track.artist) containsString:SGZarzFold(lead)]) continue;
        if (SGZarzDurationMatches(durationSeconds, track.durationSeconds)) return track.trackID;
    }
    return nil;
}

// The web client credentials Tidal's own player asks with, from the official
// extension's pins. When Tidal rotates them the search fails with a clear error
// rather than guessing at the web app's scripts.
static void SGZarzWebToken(void (^done)(NSString *_Nullable token, NSString *_Nullable error)) {
    NSDate *expiresAt = nil;
    NSString *cached = [NSUserDefaults.standardUserDefaults stringForKey:
        SGZarzSessionKey(@"tidal", @"webToken")];
    expiresAt = SGZarzParseDate([NSUserDefaults.standardUserDefaults stringForKey:
        SGZarzSessionKey(@"tidal", @"webTokenExpires")]);
    if (cached.length && expiresAt && [expiresAt timeIntervalSinceDate:NSDate.date] > 0) {
        done(cached, nil);
        return;
    }
    NSMutableURLRequest *request = [[NSMutableURLRequest alloc]
        initWithURL:[NSURL URLWithString:@"https://auth.tidal.com/v1/oauth2/token"]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [request setValue:[NSString stringWithFormat:@"%@/%@", SGZarzClientName,
        SGZarzTidalAppVersion] forHTTPHeaderField:@"User-Agent"];
    NSString *pair = [NSString stringWithFormat:
        @"client_id=%@&client_secret=%@&grant_type=client_credentials",
        SGZarzURLEncode(@"txNoH4kkV41MfH25"),
        SGZarzURLEncode(@"dQjy0MinCEvxi1O4UmxvxWnDjt4cgHBPw8ll6nYBk98=")];
    request.HTTPBody = [pair dataUsingEncoding:NSUTF8StringEncoding];
    [[SGZarzURLSession() dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSDictionary *json = data.length
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSString *token = SGZarzString(json[@"access_token"]);
            if (((NSHTTPURLResponse *)response).statusCode == 200 && token.length) {
                NSInteger lifetime = [json[@"expires_in"] isKindOfClass:NSNumber.class]
                    ? [json[@"expires_in"] integerValue] : 3600;
                [NSUserDefaults.standardUserDefaults setObject:token forKey:
                    SGZarzSessionKey(@"tidal", @"webToken")];
                [NSUserDefaults.standardUserDefaults setObject:
                    SGZarzWriteDate([NSDate dateWithTimeIntervalSinceNow:MAX(60, lifetime - 60)])
                    forKey:SGZarzSessionKey(@"tidal", @"webTokenExpires")];
                done(token, nil);
                return;
            }
            done(nil, @"the Tidal catalog refused the web token");
        }] resume];
}

// One catalog GET, the way the official extension asks: the public tokens first,
// then the web session's bearer when those are refused.
static void SGZarzTidalBearerGet(NSString *url, NSString *token,
                                 void (^done)(NSInteger, NSDictionary *_Nullable,
                                              NSString *_Nullable)) {
    NSMutableURLRequest *request = [[NSMutableURLRequest alloc]
        initWithURL:[NSURL URLWithString:url]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [request setValue:[NSString stringWithFormat:@"%@/%@", SGZarzClientName,
        SGZarzTidalAppVersion] forHTTPHeaderField:@"User-Agent"];
    [request setValue:[NSString stringWithFormat:@"Bearer %@", token]
        forHTTPHeaderField:@"Authorization"];
    [[SGZarzURLSession() dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSDictionary *json = data.length
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            done(((NSHTTPURLResponse *)response).statusCode ?: -1,
                 [json isKindOfClass:NSDictionary.class] ? json : nil,
                 error.localizedDescription ?: nil);
        }] resume];
}

static void SGZarzTidalPublicGet(NSString *url, NSArray<NSString *> *tokens, NSUInteger index,
                                 void (^done)(NSInteger, NSDictionary *_Nullable,
                                              NSString *_Nullable)) {
    NSMutableURLRequest *request = [[NSMutableURLRequest alloc]
        initWithURL:[NSURL URLWithString:url]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [request setValue:[NSString stringWithFormat:@"%@/%@", SGZarzClientName,
        SGZarzTidalAppVersion] forHTTPHeaderField:@"User-Agent"];
    [request setValue:tokens[index] forHTTPHeaderField:@"x-tidal-token"];
    [[SGZarzURLSession() dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = ((NSHTTPURLResponse *)response).statusCode ?: -1;
            NSDictionary *json = data.length
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if (![json isKindOfClass:NSDictionary.class]) json = nil;
            if (status == 200) {
                done(status, json, nil);
                return;
            }
            if (index + 1 < tokens.count) {
                SGZarzTidalPublicGet(url, tokens, index + 1, done);
                return;
            }
            SGZarzWebToken(^(NSString *token, NSString *tokenError) {
                if (!token.length) {
                    done(status, json, tokenError ?: @"no public token answered");
                    return;
                }
                SGZarzTidalBearerGet(url, token, done);
            });
        }] resume];
}

static void SGZarzTidalGet(NSString *path, NSString *query, BOOL webFirst,
                           void (^done)(NSInteger status, NSDictionary *_Nullable json,
                                        NSString *_Nullable error)) {
    NSString *url = [NSString stringWithFormat:
        @"https://tidal.com/v1/%@?countryCode=US&locale=en_US&deviceType=BROWSER%@",
        path, query.length ? [@"&" stringByAppendingString:query] : @""];
    NSArray<NSString *> *tokens = @[@"CzET4vdadNUFQ5JU", @"49YxDN9a2aFV6RTG"];
    if (!webFirst) {
        SGZarzTidalPublicGet(url, tokens, 0, done);
        return;
    }
    // Search has stopped answering the public x-tidal-token header; the extension
    // asks with the signed-out web session first and keeps the public tokens as fallback.
    SGZarzWebToken(^(NSString *token, NSString *tokenError) {
        if (!token.length) {
            SGZarzTidalPublicGet(url, tokens, 0, done);
            return;
        }
        SGZarzTidalBearerGet(url, token,
            ^(NSInteger status, NSDictionary *json, NSString *error) {
                if (status == 200) {
                    done(status, json, nil);
                    return;
                }
                SGZarzTidalPublicGet(url, tokens, 0, done);
            });
    });
}

// The candidates, asked one after another: the first query that matches ends it, so
// the common case costs the catalog one search.
static void SGZarzSearchAsk(NSString *provider, NSArray<NSString *> *candidates,
                            NSString *isrc, NSString *title, NSString *artist,
                            NSInteger durationSeconds, NSUInteger index,
                            void (^done)(NSString *_Nullable trackID, NSString *_Nullable error)) {
    if (index >= candidates.count) {
        done(nil, @"the catalog offered nothing like it");
        return;
    }
    NSString *encoded = SGZarzURLEncode(candidates[index]);
    void (^next)(void) = ^{
        SGZarzSearchAsk(provider, candidates, isrc, title, artist, durationSeconds,
            index + 1, done);
    };
    if ([provider isEqualToString:@"tidal"]) {
        SGZarzTidalGet(@"search/tracks",
            [NSString stringWithFormat:@"query=%@&limit=%lu&offset=0",
                encoded, (unsigned long)kZarzSearchLimit], YES,
            ^(NSInteger status, NSDictionary *json, NSString *error) {
                if (status == 200 && json) {
                    NSString *trackID = SGZarzMatchTrack(SGZarzTidalTracks(json),
                        isrc, title, artist, durationSeconds);
                    if (trackID.length) {
                        done(trackID, nil);
                        return;
                    }
                }
                next();
            });
        return;
    }
    SGZarzSignedRequest(@"qobuz", @"GET",
        [NSString stringWithFormat:@"/qbz/track/search?query=%@&limit=%lu&offset=0&app_id=798273057",
            encoded, (unsigned long)kZarzSearchLimit],
        nil, nil, SGZarzQobuzAppVersion,
        ^(NSInteger status, NSDictionary *json, NSDictionary *headers, NSError *error) {
            if (status == 200 && json) {
                NSString *trackID = SGZarzMatchTrack(SGZarzQobuzTracks(json),
                    isrc, title, artist, durationSeconds);
                if (trackID.length) {
                    done(trackID, nil);
                    return;
                }
            }
            next();
        });
}

static void SGZarzSearchCatalog(NSString *provider, NSArray<NSString *> *candidates,
                                NSString *isrc, NSString *title, NSString *artist,
                                NSInteger durationSeconds,
                                void (^done)(NSString *_Nullable trackID, NSString *_Nullable error)) {
    if (!candidates.count) {
        done(nil, @"the track has no name to ask with");
        return;
    }
    SGZarzSearchAsk(provider, candidates, isrc, title, artist, durationSeconds, 0, done);
}

// When the gateway's Atmos upstream keeps answering 5xx, asking Atmos first costs every
// song its head start; for a while the lossless tiers lead and Atmos walks last.
static NSDate *SGZarzAtmosDownUntil;
static BOOL SGZarzAtmosDown(void) {
    NSDate *until = SGZarzAtmosDownUntil;
    return until && [until timeIntervalSinceDate:NSDate.date] > 0;
}

#pragma mark Tiers

#pragma mark Providers

// One tier: which provider takes it, the request value its dl body carries, and what
// the answer reports as its quality.
@interface SGZarzTier : NSObject
@property (nonatomic, copy) NSString *provider;   // "tidal" | "qobuz"
@property (nonatomic, copy) NSString *request;    // the dl body's quality value
@property (nonatomic, copy) NSString *label;      // what the stream reports
@end
@implementation SGZarzTier
@end

static NSString *SGZarzQobuzTrackURL(NSString *trackID) {
    return [NSString stringWithFormat:@"https://open.qobuz.com/track/%@", trackID];
}

static NSString *SGZarzQobuzBitLabel(NSInteger bitDepth, NSString *request) {
    if ([request isEqualToString:@"320"]) return @"HIGH";
    if (bitDepth > 0) return bitDepth > 16 ? @"HI_RES_LOSSLESS" : @"LOSSLESS";
    return [request isEqualToString:@"cd"] ? @"LOSSLESS" : @"HI_RES_LOSSLESS";
}

// One tier's dl call, answered with a ready stream. The Atmos tier's manifest is
// fetched and joined here, so the coordinator always receives one whole file.
static void SGZarzTryTier(SGZarzTier *tier, NSString *trackID, NSString *ticket,
                          NSString *title,
                          void (^done)(SGExternalStream *_Nullable, NSString *_Nullable)) {
    NSString *appVersion = [tier.provider isEqualToString:@"tidal"]
        ? SGZarzTidalAppVersion : SGZarzQobuzAppVersion;
    NSDictionary *extra = ticket.length ? @{@"X-Zarz-Ticket": ticket} : nil;
    void (^finishStream)(SGExternalStream *) = ^(SGExternalStream *stream) {
        done(stream, nil);
    };

    if ([tier.provider isEqualToString:@"tidal"]) {
        SGZarzSignedRequest(@"tidal", @"POST", @"/dl/tid",
            [tier.request isEqualToString:@"DOLBY_ATMOS"]
                ? @{@"id": trackID, @"endpoint": @"manifests", @"formats": @[@"EAC3_JOC"]}
                : @{@"id": trackID, @"quality": tier.request},
            extra, appVersion,
            ^(NSInteger status, NSDictionary *json, NSDictionary *headers, NSError *error) {
                if (status != 200 || !json) {
                    done(nil, [NSString stringWithFormat:@"%@ answered %ld",
                        tier.request, (long)status]);
                    return;
                }
                NSDictionary *data = [json[@"data"] isKindOfClass:NSDictionary.class]
                    ? json[@"data"] : nil;
                if ([tier.request isEqualToString:@"DOLBY_ATMOS"]) {
                    NSDictionary *inner = [data[@"data"] isKindOfClass:NSDictionary.class]
                        ? data[@"data"] : nil;
                    NSDictionary *attributes = [inner[@"attributes"] isKindOfClass:NSDictionary.class]
                        ? inner[@"attributes"] : nil;
                    if (!attributes) {
                        done(nil, @"the manifest payload was missing");
                        return;
                    }
                    BOOL atmos = NO;
                    for (id format in [attributes[@"formats"] isKindOfClass:NSArray.class]
                            ? attributes[@"formats"] : @[])
                        if ([SGZarzString(format).uppercaseString isEqualToString:@"EAC3_JOC"])
                            atmos = YES;
                    if (!atmos) {
                        done(nil, @"the track has no EAC3_JOC edition");
                        return;
                    }
                    NSURL *mpd = [NSURL URLWithString:SGZarzString(attributes[@"uri"]) ?: @""];
                    if (!mpd.scheme.length) {
                        done(nil, @"the manifest URI was empty");
                        return;
                    }
                    SGZarzStatus(@"fetching the Atmos manifest");
                    NSMutableURLRequest *fetch = [[NSMutableURLRequest alloc] initWithURL:mpd
                        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
                    [fetch setValue:@"application/dash+xml,text/xml,application/xml;q=0.9,*/*;q=0.8"
                        forHTTPHeaderField:@"Accept"];
                    [fetch setValue:[NSString stringWithFormat:@"%@/%@", SGZarzClientName,
                        SGZarzTidalAppVersion] forHTTPHeaderField:@"User-Agent"];
                    [[SGZarzURLSession() dataTaskWithRequest:fetch
                        completionHandler:^(NSData *payload, NSURLResponse *reply, NSError *manifestError) {
                            NSString *text = SGZarzJSONText(payload);
                            if (((NSHTTPURLResponse *)reply).statusCode != 200 || !text.length) {
                                done(nil, @"the Atmos manifest did not answer");
                                return;
                            }
                            SGZarzManifestParts *parts = nil;
                            NSURL *direct = nil;
                            NSString *codec = nil, *parseError = nil;
                            SGZarzParseManifest(text, mpd, &parts, &direct, &codec, &parseError);
                            SGExternalStream *(^streamWith)(NSURL *url) = ^(NSURL *url) {
                                SGExternalStream *stream = [SGExternalStream new];
                                stream.url = url;
                                stream.kind = @"audio";
                                stream.delivery = @"direct";
                                stream.quality = tier.label;
                                stream.title = title;
                                stream.codec = @"eac3";
                                return stream;
                            };
                            if (direct) {
                                finishStream(streamWith(direct));
                                return;
                            }
                            if (!parts) {
                                done(nil, parseError ?: @"the manifest did not parse");
                                return;
                            }
                            NSString *name = [NSString stringWithFormat:@"tid-%@.mp4", trackID];
                            SGZarzAssemble(parts,
                                [SGZarzAssemblyDirectory() stringByAppendingPathComponent:name],
                                ^(NSURL *file, NSString *assembleError) {
                                    if (!file) {
                                        done(nil, assembleError);
                                        return;
                                    }
                                    finishStream(streamWith(file));
                                });
                        }] resume];
                    return;
                }
                // The playbackinfo shape: a BTS manifest with a direct URL.
                NSString *presentation = (SGZarzString(data[@"assetPresentation"]) ?: @"").uppercaseString;
                if ([presentation isEqualToString:@"PREVIEW"]) {
                    done(nil, @"the catalog answered a preview");
                    return;
                }
                NSString *audioQuality = (SGZarzString(data[@"audioQuality"]) ?: @"").uppercaseString;
                NSString *audioMode = (SGZarzString(data[@"audioMode"]) ?: @"").uppercaseString;
                NSString *manifestMime = (SGZarzString(data[@"manifestMimeType"]) ?: @"").lowercaseString;
                if ([audioQuality isEqualToString:@"DOLBY_ATMOS"]
                    || [audioMode isEqualToString:@"DOLBY_ATMOS"]) {
                    done(nil, @"the catalog answered an Atmos payload to a FLAC tier");
                    return;
                }
                BOOL lossy = [audioQuality isEqualToString:@"LOW"]
                    || ([audioQuality isEqualToString:@"HIGH"]
                        && ![tier.request isEqualToString:@"HIGH"]);
                for (NSString *mime in @[@"audio/aac", @"audio/mpeg", @"audio/opus",
                                         @"audio/eac3", @"audio/ac3", @"audio/ac4"])
                    if ([manifestMime containsString:mime]) lossy = YES;
                if (lossy) {
                    done(nil, @"the catalog answered a lossy tier");
                    return;
                }
                NSString *manifestB64 = SGZarzString(data[@"manifest"]);
                if (!manifestB64.length) {
                    done(nil, @"the playback payload carried no manifest");
                    return;
                }
                NSData *manifestData = [[NSData alloc]
                    initWithBase64EncodedString:manifestB64
                    options:NSDataBase64DecodingIgnoreUnknownCharacters];
                NSString *text = SGZarzJSONText(manifestData);
                if (!text.length) {
                    done(nil, @"the manifest did not decode");
                    return;
                }
                SGZarzManifestParts *parts = nil;
                NSURL *direct = nil;
                NSString *codec = nil, *parseError = nil;
                SGZarzParseManifest(text, nil, &parts, &direct, &codec, &parseError);
                if (parts) {
                    // The gateway hands lossless tiers over as MPD manifests as often as
                    // direct URLs — the official runtime joins either shape. Fetch the
                    // init and media segments and answer with the joined file, the way
                    // the Atmos tier does.
                    NSString *name = [NSString stringWithFormat:@"tid-%@-%@.mp4",
                        trackID, tier.request];
                    SGZarzStatus(@"joining the lossless manifest");
                    SGZarzAssemble(parts,
                        [SGZarzAssemblyDirectory() stringByAppendingPathComponent:name],
                        ^(NSURL *file, NSString *assembleError) {
                            if (!file) {
                                done(nil, assembleError);
                                return;
                            }
                            SGExternalStream *joined = [SGExternalStream new];
                            joined.url = file;
                            joined.kind = @"audio";
                            joined.delivery = @"direct";
                            joined.quality = SGZarzString(data[@"audioQuality"]) ?: tier.label;
                            joined.title = SGZarzString(data[@"trackTitle"]) ?: title;
                            joined.codec = @"flac";
                            done(joined, nil);
                        });
                    return;
                }
                if (!direct) {
                    done(nil, @"the lossless payload named neither a file nor a manifest");
                    return;
                }
                SGExternalStream *stream = [SGExternalStream new];
                stream.url = direct;
                stream.kind = @"audio";
                stream.delivery = @"direct";
                stream.quality = SGZarzString(data[@"audioQuality"]) ?: tier.label;
                stream.title = SGZarzString(data[@"trackTitle"]) ?: title;
                stream.codec = codec ?: @"flac";
                done(stream, nil);
            });
        return;
    }

    // Qobuz: one signed POST per tier, the URL-shaped ticket bound to the body.
    SGZarzSignedRequest(@"qobuz", @"POST", @"/dl/qbz", @{
        @"quality": tier.request,
        @"upload_to_r2": @NO,
        @"id": trackID,
        @"type": @"track",
        @"url": SGZarzQobuzTrackURL(trackID),
    }, extra, appVersion, ^(NSInteger status, NSDictionary *json, NSDictionary *headers, NSError *error) {
        if (status != 200 || !json) {
            done(nil, [NSString stringWithFormat:@"Qobuz %@ answered %ld",
                tier.request, (long)status]);
            return;
        }
        NSDictionary *nested = [json[@"data"] isKindOfClass:NSDictionary.class] ? json[@"data"] : nil;
        NSString *detail = SGZarzString(json[@"error"]) ?: SGZarzString(json[@"detail"]);
        if (detail.length || ([json[@"success"] isKindOfClass:NSNumber.class]
                && ![json[@"success"] boolValue])) {
            done(nil, detail.length ? detail : @"the Qobuz provider refused the tier");
            return;
        }
        BOOL preview = ([json[@"preview"] isKindOfClass:NSNumber.class] && [json[@"preview"] boolValue])
            || ([nested[@"preview"] isKindOfClass:NSNumber.class] && [nested[@"preview"] boolValue]);
        if (preview) {
            done(nil, @"the Qobuz payload was a preview");
            return;
        }
        NSString *url = SGZarzString(json[@"download_url"]) ?: SGZarzString(json[@"url"])
            ?: SGZarzString(json[@"link"]) ?: SGZarzString(nested[@"download_url"])
            ?: SGZarzString(nested[@"url"]) ?: SGZarzString(nested[@"link"]);
        if (!url.length) {
            done(nil, @"the Qobuz payload carried no URL");
            return;
        }
        NSInteger bitDepth = [(SGZarzString(json[@"bit_depth"])
            ?: SGZarzString(nested[@"bit_depth"]) ?: @"0") integerValue];
        NSURL *direct = [NSURL URLWithString:url];
        if (!direct.scheme.length) {
            done(nil, @"the Qobuz payload had no reachable URL");
            return;
        }
        SGExternalStream *stream = [SGExternalStream new];
        stream.url = direct;
        stream.kind = @"audio";
        stream.delivery = @"direct";
        stream.quality = SGZarzQobuzBitLabel(bitDepth, tier.request);
        stream.title = title;
        stream.codec = @"flac";
        done(stream, nil);
    });
}

static void SGZarzComplete(void (^done)(SGExternalStream *_Nullable, NSString *_Nullable),
                           SGExternalStream *_Nullable stream, NSString *_Nullable error) {
    dispatch_async(dispatch_get_main_queue(), ^{
        done(stream, error);
    });
}

#pragma mark One rung

// One provider's walk through one rung: session, match, ticket, then the provider's
// own tiers for the rung (Qobuz's hi-res rides hi-res-max and hi-res), a single retry
// on a 5xx/429 the way the official runtime retries. The walk is an object, so each
// completion holds it for exactly as long as it runs — no block cycle, no dangling
// recursion. A tier the upstream keeps refusing marks Atmos as down, so later songs
// stop paying for it first.
@interface SGZarzRungWalk : NSObject
@property (nonatomic, copy) NSString *provider, *tierRequest, *trackID, *ticket, *title, *lastError;
@property (nonatomic, copy) NSArray<NSString *> *requests;
@property (nonatomic) double deadline;
@property (nonatomic) NSUInteger index, retry, epoch;
@property (nonatomic, copy) void (^finish)(SGExternalStream *_Nullable, NSString *_Nullable);
- (void)step;
@end

@implementation SGZarzRungWalk
- (void)step {
    // A newer fetch (a chip pick, a song change) supersedes this walk: stop asking.
    if (self.epoch != SGExternalAudioFetchEpoch()) {
        self.finish(nil, @"superseded");
        return;
    }
    if (self.index >= self.requests.count) {
        self.finish(nil, self.lastError ?: @"the tier ran out");
        return;
    }
    SGZarzTier *tier = [SGZarzTier new];
    tier.provider = self.provider;
    tier.request = self.requests[self.index];
    tier.label = self.tierRequest;
    SGZarzStatus([NSString stringWithFormat:@"asking %@ for %@", self.provider, tier.request]);
    SGZarzRungWalk *walk = self;
    SGZarzTryTier(tier, self.trackID, self.ticket, self.title,
        ^(SGExternalStream *stream, NSString *error) {
            if (stream) {
                walk.finish(stream, nil);
                return;
            }
            if (error.length) SGLog(@"zarz: %@ skipped (%@)", tier.request, error);
            BOOL transient = [error rangeOfString:@"answered 5"].location != NSNotFound
                || [error rangeOfString:@"answered 429"].location != NSNotFound;
            if (transient && [tier.request isEqualToString:@"DOLBY_ATMOS"])
                dispatch_async(dispatch_get_main_queue(), ^{
                    SGZarzAtmosDownUntil = [NSDate dateWithTimeIntervalSinceNow:15 * 60];
                });
            if (transient && walk.retry == 0 && NSDate.date.timeIntervalSince1970 <= walk.deadline) {
                SGZarzRungWalk *again = [walk copy];
                again.retry = 1;
                again.lastError = error.length ? error : walk.lastError;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                    dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                        [again step];
                    });
                return;
            }
            SGZarzRungWalk *nextWalk = [walk copy];
            nextWalk.index = walk.index + 1;
            nextWalk.lastError = error.length ? error : walk.lastError;
            [nextWalk step];
        });
}

- (id)copyWithZone:(NSZone *)zone {
    SGZarzRungWalk *copy = [SGZarzRungWalk new];
    copy.provider = self.provider;
    copy.tierRequest = self.tierRequest;
    copy.trackID = self.trackID;
    copy.ticket = self.ticket;
    copy.title = self.title;
    copy.lastError = self.lastError;
    copy.requests = self.requests;
    copy.deadline = self.deadline;
    copy.index = self.index;
    copy.retry = self.retry;
    copy.finish = self.finish;
    return copy;
}

@end

// One provider's answer to one rung: session, match, ticket, then the rung walk.
static void SGZarzProviderTier(NSString *provider, NSArray<NSString *> *requests,
                               NSString *tierRequest, NSString *title, NSString *artist,
                               NSString *isrc, NSInteger duration, double deadline,
                               void (^finish)(SGExternalStream *_Nullable, NSString *_Nullable)) {
    NSString *appVersion = [provider isEqualToString:@"tidal"]
        ? SGZarzTidalAppVersion : SGZarzQobuzAppVersion;
    SGZarzEnsureSession(provider, appVersion,
        ^(SGZarzSessionState *state, NSString *sessionError) {
            if (!state) {
                finish(nil, sessionError);
                return;
            }
            SGZarzSearchCatalog(provider, SGZarzCandidates(title, artist), isrc, title,
                artist, duration,
                ^(NSString *trackID, NSString *searchError) {
                    if (!trackID.length) {
                        finish(nil, searchError ?: @"the catalog offered nothing like it");
                        return;
                    }
                    NSString *shortProvider = [provider isEqualToString:@"tidal"] ? @"tid" : @"qbz";
                    NSString *resource = [provider isEqualToString:@"tidal"]
                        ? trackID : SGZarzQobuzTrackURL(trackID);
                    SGZarzDownloadTicket(shortProvider,
                        SGZarzResourceHash(shortProvider, @"track", resource), appVersion,
                        ^(NSString *ticket, NSString *ticketError) {
                            if (!ticket.length) {
                                finish(nil, ticketError);
                                return;
                            }
                            SGZarzRungWalk *walk = [SGZarzRungWalk new];
                            walk.provider = provider;
                            walk.requests = requests;
                            walk.tierRequest = tierRequest;
                            walk.trackID = trackID;
                            walk.ticket = ticket;
                            walk.title = title;
                            walk.deadline = deadline;
                            walk.epoch = SGExternalAudioFetchEpoch();
                            walk.finish = finish;
                            [walk step];
                        });
                });
        });
}

void SGExternalZarzFetchTier(SGExternalZarzRequest *request, NSString *tier,
                             void (^done)(SGExternalStream *_Nullable stream,
                                          NSString *_Nullable error)) {
    if (!request.title.length) {
        SGZarzComplete(done, nil, @"the track has no name to ask with");
        return;
    }
    NSString *tierRequest = tier ?: @"";
    NSDictionary *legs = @{
        @"DOLBY_ATMOS": @{ @"tidal": @[@"DOLBY_ATMOS"] },
        @"HI_RES_LOSSLESS": @{ @"tidal": @[@"HI_RES_LOSSLESS"],
                               @"qobuz": @[@"hi-res-max", @"hi-res"] },
        @"LOSSLESS": @{ @"tidal": @[@"LOSSLESS"], @"qobuz": @[@"cd"] },
        @"HIGH": @{ @"tidal": @[@"HIGH"], @"qobuz": @[@"320"] },
    };
    NSDictionary *rungs = legs[tierRequest];
    if (![rungs isKindOfClass:NSDictionary.class] || !rungs.count) {
        SGZarzComplete(done, nil, [NSString stringWithFormat:
            @"%@ is not a zarz tier", tierRequest]);
        return;
    }
    if ([tierRequest isEqualToString:@"DOLBY_ATMOS"] && SGZarzAtmosDown()) {
        SGZarzComplete(done, nil, @"the Atmos upstream is down");
        return;
    }
    SGZarzSweepOldFiles();
    double deadline = NSDate.date.timeIntervalSince1970 + kZarzFetchDeadline;
    NSArray<NSString *> *providers = @[@"tidal", @"qobuz"];
    NSMutableArray<NSArray *> *raced = [NSMutableArray new];
    for (NSString *provider in providers) {
        NSArray<NSString *> *requests = rungs[provider];
        if (requests.count) [raced addObject:@[provider, requests]];
    }

    // The first playable answer wins; the other legs' late results are dropped, and
    // when every leg has run dry their failures are reported together.
    __block BOOL settled = NO;
    NSMutableArray<NSString *> *failures = [NSMutableArray new];
    void (^finish)(SGExternalStream *, NSString *) = ^(SGExternalStream *stream, NSString *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (settled) return;
            if (stream) {
                settled = YES;
                stream.source = @"zarz";
                if (stream.durationMs <= 0 && request.durationSeconds > 0)
                    stream.durationMs = request.durationSeconds * 1000;
                SGZarzComplete(done, stream, nil);
                return;
            }
            if (error.length) [failures addObject:error];
            if (failures.count < raced.count) return;   // the other legs may still answer
            settled = YES;
            SGZarzComplete(done, nil, [failures componentsJoinedByString:@" · "]);
        });
    };
    for (NSArray *leg in raced)
        SGZarzProviderTier(leg.firstObject, leg.lastObject, tierRequest,
            request.title, request.artist, request.isrc, request.durationSeconds,
            deadline, finish);
}

// The chain's zarz hook: installed at load, so a build without this file simply
// leaves the hook empty and the chain never asks here.
@interface SGZarzLoader : NSObject
@end
@implementation SGZarzLoader
+ (void)load {
    SGExternalChainSetZarzFetcher(^(NSString *title, NSString *artist, NSString *album,
        NSString *isrc, NSInteger durationSeconds, NSInteger quality, NSString *tier,
        void (^done)(SGExternalStream *, NSString *)) {
            SGExternalZarzRequest *request = [SGExternalZarzRequest new];
            request.title = title;
            request.artist = artist;
            request.album = album;
            request.isrc = isrc;
            request.durationSeconds = durationSeconds;
            request.quality = quality;
            SGExternalZarzFetchTier(request, tier, done);
        });
}
@end
