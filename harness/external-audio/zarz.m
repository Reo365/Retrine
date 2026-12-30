// The zarz source on the host: the signing vector, the resource hashes, the wire
// headers (and their separation from geeked), the manifest readers, and the chain's
// priority, enable and failure-isolation rules.
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonCrypto.h>
#import <objc/runtime.h>
#import <stdlib.h>

#import "Shared/ExternalAudio/ExternalAudio.h"
#import "Shared/ExternalAudio/SGExternalAudioInternal.h"
#import "Shared/ExternalAudio/SGExternalGeeked.h"
#import "Shared/ExternalAudio/SGExternalTurnstile.h"
#import "Shared/ExternalAudio/SGExternalZarz.h"
#import "Shared/ExternalAudio/SGExternalZarzInternal.h"

// The host keeps no mod log: the remembering behind SGLog is a no-op here.
static NSUInteger sgFetchEpoch = 1;
NSUInteger SGExternalAudioFetchEpoch(void) { return sgFetchEpoch; }

NSInteger SGExternalAudioPreferredQuality(void) {
    return SGExternalAudioQualityDolbyAtmos;
}
BOOL SGExternalNetworkAffordable(void) { return YES; }
void SGLogRemember(NSString *line) {}
NSArray<NSDictionary *> *SGLogRecent(uint64_t after) { return @[]; }
uint64_t SGLogLastSeq(void) { return 0; }

#define REQUIRE(test) do { if (!(test)) { \
    fprintf(stderr, "FAIL: %s\n", #test); exit(1); \
} } while (0)

static NSMutableDictionary<NSString *, NSNumber *> *prefs;
static NSString *lastStatus;

NSInteger SGInt(NSString *key, NSInteger fallback) {
    return prefs[key] ? prefs[key].integerValue : fallback;
}
void SGSetInt(NSString *key, NSInteger value) {
    prefs[key] = @(value);
}
void SGExternalAudioSetStatus(NSString *status) { lastStatus = status; }
NSString *SGExternalAudioStatus(void) { return lastStatus; }
NSString *SGExternalAudioServerBase(void) { return SGExternalAudioDefaultServer; }
NSString *SGExternalAudioOrigin(void) { return SGExternalAudioDefaultOrigin; }
NSString *SGExternalAudioUserAgent(void) { return @"harness"; }
void SGExternalTurnstileJWT(BOOL forceRefresh,
                            void (^done)(NSString *_Nullable jwt, NSString *_Nullable error)) {
    done(@"test-jwt", nil);
}
NSString *SGExternalTurnstileCachedJWT(void) { return @"test-jwt"; }
double SGExternalTurnstileJWTExpiry(NSString *jwt) { return 0; }
void SGZarzChallengeGrant(NSString *challengeID, NSString *appVersion,
                          void (^done)(NSString *_Nullable grant, NSString *_Nullable error)) {
    done(nil, @"not used on the host");
}
NSString *SGZarzGatewayCookieHeader(void) { return nil; }

static NSString *sha256Hex(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof(digest) * 2];
    for (NSUInteger i = 0; i < sizeof(digest); i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

// --- Geeked request double ------------------------------------------------------------

static NSInteger geekedMode;   // 0: 404; 1: direct lossless stream
static NSInteger geekedRequests;

@interface GeekedRequestProtocol : NSURLProtocol
@end

@implementation GeekedRequestProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    return [request.URL.host isEqualToString:@"music-api.geeked.wtf"];
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)stopLoading {}
- (void)startLoading {
    @synchronized (prefs) { geekedRequests++; }
    NSInteger status = 404;
    NSDictionary *body = @{@"detail": @"no lossless item"};
    if (geekedMode == 1) {
        status = 200;
        body = @{@"data": @{@"track": @{@"title": @"Test Song", @"duration_ms": @180000},
            @"playback": @[@{@"url": @"https://cdn.example/geeked.flac", @"kind": @"audio",
                @"delivery": @"direct", @"quality": @"LOSSLESS", @"codec": @"flac"}]}};
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
        statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Type": @"application/json"}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:data];
    [self.client URLProtocolDidFinishLoading:self];
}
@end

// --- Zarz gateway double --------------------------------------------------------------
// SGZarzURLSession is an ephemeral session of its own, so the registered protocol class
// is added to ephemeral configurations for the length of this process.

static NSInteger gatewayMode;   // 1 direct bootstrap; 2 refresh ok; 3 refresh detail; 4 refresh extends; 5 401
static NSInteger bootstrapCalls;
static NSInteger refreshCalls;
static NSMutableArray<NSURLRequest *> *gatewayRequests;
static NSMutableArray<NSData *> *gatewayBodies;
static NSString *gatewayDirectID;

static NSData *gatewayRequestBody(NSURLRequest *request) {
    if (request.HTTPBody) return request.HTTPBody;
    NSInputStream *stream = request.HTTPBodyStream;
    if (!stream) return nil;
    [stream open];
    NSMutableData *data = [NSMutableData new];
    uint8_t buffer[4096];
    while (stream.hasBytesAvailable) {
        NSInteger count = [stream read:buffer maxLength:sizeof(buffer)];
        if (count <= 0) break;
        [data appendBytes:buffer length:(NSUInteger)count];
    }
    [stream close];
    return data;
}

@interface ZarzGatewayProtocol : NSURLProtocol
@end

@implementation ZarzGatewayProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    return [request.URL.host isEqualToString:@"api.zarz.moe"]
        || [request.URL.host isEqualToString:@"segments.example"];
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)stopLoading {}
- (void)startLoading {
    if ([self.request.URL.host isEqualToString:@"segments.example"]) {
        // The assembly's stand-in CDN: the init segment and one payload per numbered
        // media segment — segment k answers k+1 copies of its own letter, so the
        // joined file proves the manifest's order was kept.
        NSString *path = self.request.URL.path;
        NSData *payload = nil;
        // One segment run is 512 copies of the segment's own letter; segment k
        // answers k+1 of those runs, so the join has real size and a checkable order.
        if ([path isEqualToString:@"/init"]) payload = [@"INIT" dataUsingEncoding:NSUTF8StringEncoding];
        else if ([path hasPrefix:@"/seg-"]) {
            NSInteger index = [[path substringFromIndex:5] integerValue];
            if (index >= 0 && index < 8) {
                char letter = (char)('a' + index);
                NSMutableData *run = [NSMutableData data];
                for (NSInteger i = 0; i < 512; i++) [run appendBytes:&letter length:1];
                NSMutableData *repeated = [NSMutableData new];
                for (NSInteger i = 0; i <= index; i++) [repeated appendData:run];
                payload = repeated;
            }
        }
        NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
            statusCode:payload ? 200 : 404 HTTPVersion:@"HTTP/1.1"
            headerFields:@{@"Content-Type": @"application/octet-stream"}];
        [self.client URLProtocol:self didReceiveResponse:response
            cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        if (payload) [self.client URLProtocol:self didLoadData:payload];
        [self.client URLProtocolDidFinishLoading:self];
        return;
    }
    NSString *path = self.request.URL.path;
    NSInteger status = 200;
    NSDictionary *body = @{};
    @synchronized (prefs) {
        [gatewayRequests addObject:[self.request copy]];
        NSData *requestData = gatewayRequestBody(self.request);
        if (requestData) [gatewayBodies addObject:requestData];
        if ([path isEqualToString:@"/v2/bootstrap"]) {
            bootstrapCalls++;
            if (gatewayMode == 1 || gatewayMode == 3) {
                body = @{@"session_id": gatewayDirectID ?: @"direct-id",
                         @"session_secret": @"direct-secret",
                         @"expires_at": SGZarzWriteDate([NSDate dateWithTimeIntervalSinceNow:7200]),
                         @"refresh_after": SGZarzWriteDate([NSDate dateWithTimeIntervalSinceNow:7000])};
            } else {
                status = 404;
            }
        } else if ([path isEqualToString:@"/v2/session/refresh"]) {
            refreshCalls++;
            if (gatewayMode == 2) {
                body = @{@"ok": @YES};
            } else if (gatewayMode == 3) {
                body = @{@"detail": @"refresh refused"};
            } else if (gatewayMode == 4) {
                body = @{@"expires_at": SGZarzWriteDate([NSDate dateWithTimeIntervalSinceNow:7200]),
                         @"refresh_after": SGZarzWriteDate([NSDate dateWithTimeIntervalSinceNow:7000])};
            } else {
                status = 404;
            }
        } else if ([path isEqualToString:@"/v2/tickets"]) {
            if (gatewayMode == 6) {
                body = @{@"ticket_id": @"ticket-1"};
            } else {
                status = 401;
                body = @{@"error": @"session expired"};
            }
        } else {
            status = 404;
        }
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
        statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Type": @"application/json"}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:data];
    [self.client URLProtocolDidFinishLoading:self];
}
@end

static IMP originalEphemeralConfiguration;
static id testEphemeralConfiguration(id self, SEL _cmd) {
    NSURLSessionConfiguration *config = ((id (*)(id, SEL))originalEphemeralConfiguration)(self, _cmd);
    NSMutableArray *classes = [config.protocolClasses mutableCopy] ?: [NSMutableArray new];
    [classes insertObject:[ZarzGatewayProtocol class] atIndex:0];
    config.protocolClasses = classes;
    return config;
}

static void resetGateway(void) {
    [prefs removeAllObjects];
    gatewayMode = 0;
    bootstrapCalls = 0;
    refreshCalls = 0;
    gatewayRequests = [NSMutableArray new];
    gatewayBodies = [NSMutableArray new];
    gatewayDirectID = nil;
}

static void clearZarzDefaults(void) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    for (NSString *provider in @[@"tidal", @"qobuz"]) {
        for (NSString *field in @[@"sessionID", @"sessionSecret", @"appVersion", @"expiresAt", @"refreshAfter"])
            [defaults removeObjectForKey:SGZarzSessionKey(provider, field)];
    }
    [defaults removeObjectForKey:SGZarzSessionKey(@"device", @"installID")];
    [defaults removeObjectForKey:SGKeyExternalAudioSources];
}

// The sources the chain asks, written the way the sources page writes them: keys in
// the order they are asked, nil clears the array back to the carried-over default.
static void setSources(NSArray<NSString *> *keys) {
    if (keys) [NSUserDefaults.standardUserDefaults setObject:keys forKey:SGKeyExternalAudioSources];
    else [NSUserDefaults.standardUserDefaults removeObjectForKey:SGKeyExternalAudioSources];
}

static void storeZarzDefaults(NSString *provider, NSString *appVersion,
                              NSString *sessionID, NSString *secret,
                              NSDate *expiresAt, NSDate *refreshAfter) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:sessionID forKey:SGZarzSessionKey(provider, @"sessionID")];
    [defaults setObject:secret forKey:SGZarzSessionKey(provider, @"sessionSecret")];
    [defaults setObject:appVersion forKey:SGZarzSessionKey(provider, @"appVersion")];
    [defaults setObject:SGZarzWriteDate(expiresAt) forKey:SGZarzSessionKey(provider, @"expiresAt")];
    if (refreshAfter)
        [defaults setObject:SGZarzWriteDate(refreshAfter) forKey:SGZarzSessionKey(provider, @"refreshAfter")];
    else
        [defaults removeObjectForKey:SGZarzSessionKey(provider, @"refreshAfter")];
}

static void pumpUntil(BOOL (^finished)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:8];
    while (!finished() && deadline.timeIntervalSinceNow > 0)
        [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                              beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    REQUIRE(finished());
}

// --- Chain doubles --------------------------------------------------------------------

static NSInteger zarzCalls;
static BOOL zarzSucceeds;

static void resetChain(void) {
    [prefs removeAllObjects];
    zarzCalls = 0;
    geekedRequests = 0;
    geekedMode = 1;
    SGExternalChainSetZarzFetcher(^(NSString *title, NSString *artist, NSString *album,
        NSString *isrc, NSInteger durationSeconds, NSInteger quality, NSString *tier,
        void (^done)(SGExternalStream *, NSString *)) {
            zarzCalls++;
            if (!zarzSucceeds) {
                done(nil, @"zarz fake failure");
                return;
            }
            SGExternalStream *stream = [SGExternalStream new];
            stream.url = [NSURL URLWithString:@"https://cdn.example/zarz.flac"];
            stream.kind = @"audio";
            stream.delivery = @"direct";
            stream.quality = @"HI_RES_LOSSLESS";
            stream.title = title;
            done(stream, nil);
        });
}

static SGExternalStream *chainFetch(NSString *__autoreleasing *outError) {
    __block BOOL finished = NO;
    __block SGExternalStream *stream = nil;
    __block NSString *error = nil;
    SGExternalFetchStream(@"Test Song", @"Test Artist", @"", @"", 180,
        SGExternalAudioQualityLossless, ^(SGExternalStream *answer, NSString *why) {
            stream = answer;
            error = why;
            finished = YES;
        });
    pumpUntil(^BOOL { return finished; });
    if (outError) *outError = error;
    return stream;
}

int main(void) {
    @autoreleasepool {
        prefs = [NSMutableDictionary new];
        [NSURLProtocol registerClass:[GeekedRequestProtocol class]];
        Method ephemeral = class_getClassMethod([NSURLSessionConfiguration class],
            @selector(ephemeralSessionConfiguration));
        originalEphemeralConfiguration = method_setImplementation(ephemeral,
            (IMP)testEphemeralConfiguration);

        // --- Signing vector ---
        NSString *bodyText = @"{\"capability\":\"download_ticket\",\"provider\":\"tid\","
            @"\"resource_hash\":\"a5f4aee7d242692d616b4210cd61c48933bdb5c61b82b00d58faf966988c926c\"}";
        NSData *body = [bodyText dataUsingEncoding:NSUTF8StringEncoding];
        REQUIRE([SGZarzSignedPath(@"/tickets?foo=bar") isEqualToString:@"/v2/tickets"]);
        REQUIRE([SGZarzSignedPath(@"qbz/track/search?query=x&limit=10") isEqualToString:
            @"/v2/qbz/track/search"]);
        NSDictionary *headers = SGZarzSignedHeaders(@"POST", SGZarzSignedPath(@"/tickets"),
            body, @"sess-vector-1", @"secret-vector-1", @"tidal-web@1.2.5",
            @"2026-12-30T12:00:00.000Z", @"00112233445566778899aabb");
        REQUIRE([headers[@"X-Zarz-Body-Sha256"] isEqualToString:
            @"05d93e7de2b79cbc18b458240d3128837b5609089228a3ccc4f22f6ab00456ce"]);
        REQUIRE([headers[@"X-Zarz-Signature"] isEqualToString:
            @"RxvKDPT8WZswyXKw4xz90Ndkum4uzbZ93S5QrGejOh8"]);
        REQUIRE([headers[@"X-Zarz-Session"] isEqualToString:@"sess-vector-1"]);
        REQUIRE([headers[@"X-Zarz-Timestamp"] isEqualToString:@"2026-12-30T12:00:00.000Z"]);
        REQUIRE([headers[@"X-Zarz-Nonce"] isEqualToString:@"00112233445566778899aabb"]);
        REQUIRE([headers[@"X-Zarz-App-Version"] isEqualToString:@"tidal-web@1.2.5"]);
        REQUIRE([headers[@"X-Zarz-Platform"] isEqualToString:@"extension"]);
        REQUIRE(headers.count == 7);
        REQUIRE(headers[@"Origin"] == nil && headers[@"Authorization"] == nil
            && headers[@"X-Turnstile-JWT"] == nil);

        // Empty body hash and GET signing path.
        NSDictionary *getHeaders = SGZarzSignedHeaders(@"GET",
            SGZarzSignedPath(@"/qbz/track/search?query=hello%20world&limit=10&offset=0&app_id=798273057"),
            nil, @"sess-vector-1", @"secret-vector-1", @"qobuz-web@1.2.21",
            @"2026-12-30T12:00:00.000Z", @"00112233445566778899aabb");
        REQUIRE([getHeaders[@"X-Zarz-Body-Sha256"] isEqualToString:
            @"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"]);

        // --- Resource hashes ---
        REQUIRE([SGZarzResourceHash(@"tid", @"track", @"530979474") isEqualToString:
            @"a5f4aee7d242692d616b4210cd61c48933bdb5c61b82b00d58faf966988c926c"]);
        REQUIRE([SGZarzResourceHash(@"qbz", @"track",
            @"https://open.qobuz.com/track/12345") isEqualToString:
            @"f1e5062ccbf13365f84232cecd339b8accbd10c6f9d92e9973c5e76e551e1528"]);

        // --- Query encoding ---
        REQUIRE([SGZarzURLEncode(@"a b+c/d?e&f=g~._-é") isEqualToString:
            @"a%20b%2Bc%2Fd%3Fe%26f%3Dg~._-%C3%A9"]);

        // --- Session storage keys and validity ---
        REQUIRE([SGZarzSessionKey(@"tidal", @"sessionID") isEqualToString:
            @"spotifyglass.externalAudio.zarz.tidal.sessionID"]);
        SGZarzSessionState *state = [SGZarzSessionState new];
        state.sessionID = @"id";
        state.sessionSecret = @"secret";
        state.expiresAt = [NSDate dateWithTimeIntervalSinceNow:3600];
        REQUIRE(SGZarzSessionStateValid(state));
        state.sessionSecret = @"";
        REQUIRE(!SGZarzSessionStateValid(state));
        state.sessionSecret = @"secret";
        state.expiresAt = [NSDate dateWithTimeIntervalSinceNow:-1];
        REQUIRE(!SGZarzSessionStateValid(state));

        // --- MPD and BTS manifests ---
        NSString *mpd = @"<MPD><Period><AdaptationSet mimeType=\"audio/mp4\" codecs=\"ec-3\" "
            @"audioSamplingRate=\"48000\"><Representation><SegmentTemplate "
            @"initialization=\"init.mp4\" media=\"seg-$Number$-$Number$.m4s\">"
            @"<SegmentTimeline><S t=\"0\" d=\"48000\" r=\"1\"/>"
            @"<S t=\"96000\" d=\"48000\" r=\"2\"/></SegmentTimeline>"
            @"</SegmentTemplate></Representation></AdaptationSet></Period></MPD>";
        REQUIRE(([SGZarzMPDSegmentRuns(mpd) isEqualToArray:@[@2, @3]]));
        REQUIRE([SGZarzMPDAttribute(mpd, @"initialization") isEqualToString:@"init.mp4"]);
        REQUIRE([SGZarzMPDAttribute(mpd, @"media") isEqualToString:
            @"seg-$Number$-$Number$.m4s"]);
        REQUIRE([SGZarzMPDAttribute(mpd, @"audioSamplingRate") isEqualToString:@"48000"]);

        SGZarzManifestParts *parts = nil;
        NSURL *direct = nil;
        NSString *codec = nil, *parseError = nil;
        SGZarzParseManifest(mpd, [NSURL URLWithString:@"https://cdn.example/atmos/manifest.mpd"],
            &parts, &direct, &codec, &parseError);
        REQUIRE(parts != nil && direct == nil && parseError == nil);
        REQUIRE([parts.initializationURL.absoluteString isEqualToString:
            @"https://cdn.example/atmos/init.mp4"]);
        REQUIRE(parts.mediaURLs.count == 5);
        REQUIRE([parts.mediaURLs.firstObject.absoluteString isEqualToString:
            @"https://cdn.example/atmos/seg-1-1.m4s"]);
        REQUIRE([parts.mediaURLs.lastObject.absoluteString isEqualToString:
            @"https://cdn.example/atmos/seg-5-5.m4s"]);
        REQUIRE(parts.sampleRate == 48000);

        NSString *bts = @"{\"urls\":[\"https://cdn.example/track.flac\"],"
            @"\"mimeType\":\"audio/flac\",\"codecs\":\"flac\"}";
        parts = nil; direct = nil; codec = nil; parseError = nil;
        SGZarzParseManifest(bts, nil, &parts, &direct, &codec, &parseError);
        REQUIRE(parts == nil && direct != nil && parseError == nil);
        REQUIRE([direct.absoluteString isEqualToString:@"https://cdn.example/track.flac"]);
        REQUIRE([codec isEqualToString:@"flac"]);

        parts = nil; direct = nil; codec = nil; parseError = nil;
        SGZarzParseManifest(@"{", nil, &parts, &direct, &codec, &parseError);
        REQUIRE(parts == nil && direct == nil && parseError != nil);

        // Real Tidal Atmos timelines spell most of their runs without the optional
        // repeat count: <S d="..."/>. The reader counts each as one segment; reaching
        // for the missing group's range was the crash on the device.
        NSString *bareMPD = @"<MPD><Period><AdaptationSet mimeType=\"audio/mp4\" codecs=\"ec-3\" "
            @"audioSamplingRate=\"48000\"><Representation><SegmentTemplate "
            @"initialization=\"init.mp4\" media=\"seg-$Number$.m4s\">"
            @"<SegmentTimeline><S t=\"0\" d=\"192000\"/><S t=\"192000\" d=\"192000\" r=\"2\"/>"
            @"<S t=\"768000\" d=\"192000\"/></SegmentTimeline>"
            @"</SegmentTemplate></Representation></AdaptationSet></Period></MPD>";
        REQUIRE(([SGZarzMPDSegmentRuns(bareMPD) isEqualToArray:@[@1, @3, @1]]));
        parts = nil; direct = nil; codec = nil; parseError = nil;
        SGZarzParseManifest(bareMPD, [NSURL URLWithString:@"https://cdn.example/atmos/manifest.mpd"],
            &parts, &direct, &codec, &parseError);
        REQUIRE(parts != nil && direct == nil && parseError == nil);
        REQUIRE(parts.mediaURLs.count == 5);
        REQUIRE([parts.mediaURLs.firstObject.absoluteString isEqualToString:
            @"https://cdn.example/atmos/seg-1.m4s"]);
        REQUIRE([parts.mediaURLs.lastObject.absoluteString isEqualToString:
            @"https://cdn.example/atmos/seg-5.m4s"]);

        // The assembly walks its segments without blocking a caller's queue: more runs
        // than its width still finish, in the manifest's order, byte for byte.
        SGZarzManifestParts *assembleParts = [SGZarzManifestParts new];
        assembleParts.initializationURL = [NSURL URLWithString:@"https://segments.example/init"];
        NSMutableArray<NSURL *> *assembleURLs = [NSMutableArray new];
        for (NSInteger i = 0; i < 6; i++)
            [assembleURLs addObject:[NSURL URLWithString:[NSString stringWithFormat:
                @"https://segments.example/seg-%ld", (long)i]]];
        assembleParts.mediaURLs = assembleURLs;
        __block BOOL assembled = NO;
        __block NSURL *assembledFile = nil;
        __block NSString *assembleError = nil;
        NSString *assemblePath = [NSTemporaryDirectory() stringByAppendingPathComponent:
            @"zarz-assemble.m4s"];
        SGZarzAssemble(assembleParts, assemblePath, ^(NSURL *file, NSString *error) {
            assembledFile = file;
            assembleError = error;
            assembled = YES;
        });
        pumpUntil(^BOOL { return assembled; });
        REQUIRE(assembledFile != nil && assembleError == nil);
        NSMutableString *expected = [NSMutableString stringWithString:@"INIT"];
        for (NSInteger i = 0; i < 6; i++)
            for (NSInteger run = 0; run <= i; run++)
                for (NSInteger byte = 0; byte < 512; byte++)
                    [expected appendFormat:@"%c", (char)('a' + i)];
        NSString *joined = [[NSString alloc]
            initWithData:[NSData dataWithContentsOfURL:assembledFile]
            encoding:NSUTF8StringEncoding];
        REQUIRE([joined isEqualToString:expected]);

        // A segment that refuses fails the assembly with the segment's answer, and the
        // walk stops instead of waiting on the queue it was called from.
        assembleParts = [SGZarzManifestParts new];
        assembleParts.initializationURL = [NSURL URLWithString:@"https://segments.example/init"];
        assembleParts.mediaURLs = @[[NSURL URLWithString:@"https://segments.example/seg-0"],
                                    [NSURL URLWithString:@"https://segments.example/missing"]];
        assembled = NO; assembledFile = nil; assembleError = nil;
        SGZarzAssemble(assembleParts, [assemblePath stringByAppendingString:@".2"],
            ^(NSURL *file, NSString *error) {
                assembledFile = file;
                assembleError = error;
                assembled = YES;
            });
        pumpUntil(^BOOL { return assembled; });
        REQUIRE(assembledFile == nil && assembleError != nil);
        REQUIRE([assembleError rangeOfString:@"answered"].location != NSNotFound);

        // --- The complete signed request header set ---
        NSDictionary *wire = SGZarzRequestHeaders(@"POST", @"/tickets", body, nil,
            @"sess-vector-1", @"secret-vector-1", @"tidal-web@1.2.5",
            @"2026-12-30T12:00:00.000Z", @"00112233445566778899aabb", nil);
        REQUIRE([wire[@"Accept"] isEqualToString:@"application/json"]);
        REQUIRE([wire[@"Accept-Encoding"] isEqualToString:@"gzip"]);
        REQUIRE([wire[@"User-Agent"] isEqualToString:@"SpotiFLAC-Mobile/tidal-web@1.2.5"]);
        REQUIRE([wire[@"Content-Type"] isEqualToString:@"application/json"]);
        REQUIRE([wire[@"X-Zarz-Session"] isEqualToString:@"sess-vector-1"]);
        REQUIRE([wire[@"X-Zarz-Body-Sha256"] isEqualToString:
            @"05d93e7de2b79cbc18b458240d3128837b5609089228a3ccc4f22f6ab00456ce"]);
        REQUIRE([wire[@"X-Zarz-Signature"] isEqualToString:
            @"RxvKDPT8WZswyXKw4xz90Ndkum4uzbZ93S5QrGejOh8"]);
        REQUIRE([wire[@"X-Zarz-App-Version"] isEqualToString:@"tidal-web@1.2.5"]);
        REQUIRE([wire[@"X-Zarz-Platform"] isEqualToString:@"extension"]);
        REQUIRE(wire[@"Origin"] == nil && wire[@"Authorization"] == nil
            && wire[@"X-Turnstile-JWT"] == nil && wire[@"Cookie"] == nil);
        REQUIRE(wire.count == 11);
        REQUIRE([wire[@"User-Agent"] rangeOfString:@"Safari"].location == NSNotFound);
        REQUIRE([wire[@"User-Agent"] rangeOfString:@"amp_"].location == NSNotFound);

        NSDictionary *getWire = SGZarzRequestHeaders(@"GET",
            @"/qbz/track/search?query=hello%20world&limit=10&offset=0&app_id=798273057",
            nil, nil, @"sess-vector-1", @"secret-vector-1", @"qobuz-web@1.2.21",
            @"2026-12-30T12:00:00.000Z", @"00112233445566778899aabb", @"cf_clearance=abc");
        REQUIRE(getWire[@"Content-Type"] == nil);
        REQUIRE([getWire[@"Cookie"] isEqualToString:@"cf_clearance=abc"]);
        REQUIRE([getWire[@"User-Agent"] isEqualToString:@"SpotiFLAC-Mobile/qobuz-web@1.2.21"]);
        REQUIRE([getWire[@"X-Zarz-Body-Sha256"] isEqualToString:
            @"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"]);
        NSDictionary *expectedGet = SGZarzSignedHeaders(@"GET",
            SGZarzSignedPath(@"/qbz/track/search?query=hello%20world&limit=10&offset=0&app_id=798273057"),
            nil, @"sess-vector-1", @"secret-vector-1", @"qobuz-web@1.2.21",
            @"2026-12-30T12:00:00.000Z", @"00112233445566778899aabb");
        REQUIRE([getWire[@"X-Zarz-Signature"] isEqualToString:expectedGet[@"X-Zarz-Signature"]]);

        NSDictionary *extraWire = SGZarzRequestHeaders(@"POST", @"/dl/tid", body,
            @{@"X-Zarz-Ticket": @"ticket-9"}, @"sess-vector-1", @"secret-vector-1",
            @"tidal-web@1.2.5", @"2026-12-30T12:00:00.000Z", @"00112233445566778899aabb", nil);
        REQUIRE([extraWire[@"X-Zarz-Ticket"] isEqualToString:@"ticket-9"]);

        // --- The chain: the sources array, order, fallback and error isolation ---
        resetChain();
        zarzSucceeds = YES;
        setSources(nil);
        REQUIRE(([SGExternalSourceOrder() isEqualToArray:@[@"geeked"]]));
        setSources(@[@"geeked", @"zarz"]);
        REQUIRE(([SGExternalSourceOrder() isEqualToArray:@[@"geeked", @"zarz"]]));
        setSources(@[@"zarz", @"geeked"]);
        REQUIRE(([SGExternalSourceOrder() isEqualToArray:@[@"zarz", @"geeked"]]));
        setSources(@[@"zarz"]);
        REQUIRE(([SGExternalSourceOrder() isEqualToArray:@[@"zarz"]]));
        setSources(@[@"bogus"]);
        // a key that names no source is dropped, and an empty order falls back to geeked
        REQUIRE(([SGExternalSourceOrder() isEqualToArray:@[@"geeked"]]));
        // Without the zarz hook the chain stays geeked-only even when the switch is on.
        SGExternalChainSetZarzFetcher(nil);
        setSources(@[@"zarz"]);
        REQUIRE(([SGExternalSourceOrder() isEqualToArray:@[@"geeked"]]));

        // Geeked first succeeds: zarz is never asked.
        resetChain();
        setSources(@[@"geeked", @"zarz"]);
        zarzSucceeds = YES;
        geekedMode = 1;
        SGExternalStream *stream = chainFetch(NULL);
        REQUIRE(stream != nil);
        REQUIRE([stream.source isEqualToString:@"geeked"]);
        REQUIRE(zarzCalls == 0);
        REQUIRE(geekedRequests > 0);

        // Geeked first fails: zarz answers, and its source is stamped.
        resetChain();
        setSources(@[@"geeked", @"zarz"]);
        zarzSucceeds = YES;
        geekedMode = 0;
        NSString *error = nil;
        stream = chainFetch(&error);
        REQUIRE(stream != nil && error == nil);
        REQUIRE([stream.source isEqualToString:@"zarz"]);
        REQUIRE(zarzCalls == 1);
        REQUIRE(geekedRequests > 0);

        // Zarz first succeeds: geeked's budget is untouched.
        resetChain();
        setSources(@[@"zarz", @"geeked"]);
        zarzSucceeds = YES;
        geekedMode = 1;
        stream = chainFetch(NULL);
        REQUIRE(stream != nil);
        REQUIRE([stream.source isEqualToString:@"zarz"]);
        REQUIRE(geekedRequests == 0);

        // Zarz first fails: geeked still answers.
        resetChain();
        setSources(@[@"zarz", @"geeked"]);
        zarzSucceeds = NO;
        geekedMode = 1;
        stream = chainFetch(NULL);
        REQUIRE(stream != nil);
        REQUIRE([stream.source isEqualToString:@"geeked"]);
        REQUIRE(zarzCalls == 1);
        REQUIRE(geekedRequests > 0);

        // Zarz only: geeked is never asked, and its failure is the only error.
        resetChain();
        setSources(@[@"zarz"]);
        zarzSucceeds = NO;
        geekedMode = 1;
        error = nil;
        stream = chainFetch(&error);
        REQUIRE(stream == nil);
        REQUIRE(geekedRequests == 0);
        REQUIRE([error rangeOfString:@"zarz fake failure"].location != NSNotFound);

        // Both fail: each failure is reported under its own source.
        resetChain();
        setSources(@[@"geeked", @"zarz"]);
        zarzSucceeds = NO;
        geekedMode = 0;
        error = nil;
        stream = chainFetch(&error);
        REQUIRE(stream == nil);
        REQUIRE([error rangeOfString:@"geeked:"].location != NSNotFound);
        REQUIRE([error rangeOfString:@"zarz:"].location != NSNotFound);
        REQUIRE([error rangeOfString:@"zarz fake failure"].location != NSNotFound);

        // --- The session gate: direct bootstrap, refresh reuse, refresh fallback ---
        clearZarzDefaults();
        // A bootstrap for an already verified install can answer with a session directly.
        resetGateway();
        gatewayMode = 1;
        gatewayDirectID = @"direct-id";
        __block BOOL gateFinished = NO;
        __block SGZarzSessionState *gateState = nil;
        __block NSString *gateError = nil;
        SGZarzEnsureSession(@"tidal", @"tidal-web@1.2.5",
            ^(SGZarzSessionState *answer, NSString *error) {
                gateState = answer;
                gateError = error;
                gateFinished = YES;
            });
        pumpUntil(^BOOL { return gateFinished; });
        REQUIRE(gateState != nil && gateError == nil);
        REQUIRE([gateState.sessionID isEqualToString:@"direct-id"]);
        REQUIRE([gateState.sessionSecret isEqualToString:@"direct-secret"]);
        REQUIRE(SGZarzSessionStateValid(gateState));
        REQUIRE(bootstrapCalls == 1 && refreshCalls == 0);
        REQUIRE(gatewayRequests.count == 1);
        NSURLRequest *bootstrapRequest = gatewayRequests.firstObject;
        REQUIRE([bootstrapRequest.URL.path isEqualToString:@"/v2/bootstrap"]);
        REQUIRE([bootstrapRequest valueForHTTPHeaderField:@"Accept"] != nil);
        REQUIRE([[bootstrapRequest valueForHTTPHeaderField:@"Accept"] isEqualToString:@"application/json"]);
        REQUIRE([[bootstrapRequest valueForHTTPHeaderField:@"Accept-Encoding"] isEqualToString:@"gzip"]);
        REQUIRE([[bootstrapRequest valueForHTTPHeaderField:@"User-Agent"] isEqualToString:
            @"SpotiFLAC-Mobile/tidal-web@1.2.5"]);
        REQUIRE([bootstrapRequest valueForHTTPHeaderField:@"Origin"] == nil);
        REQUIRE([bootstrapRequest valueForHTTPHeaderField:@"Authorization"] == nil);
        REQUIRE([bootstrapRequest valueForHTTPHeaderField:@"X-Turnstile-JWT"] == nil);
        REQUIRE([bootstrapRequest valueForHTTPHeaderField:@"X-Zarz-Session"] == nil);
        REQUIRE([bootstrapRequest.URL.query rangeOfString:@"app_version=tidal-web%401.2.5"].location
            != NSNotFound);
        SGZarzSessionState *stored = SGZarzStoredSession(@"tidal");
        REQUIRE([stored.sessionID isEqualToString:@"direct-id"]);
        REQUIRE([stored.sessionSecret isEqualToString:@"direct-secret"]);
        REQUIRE(stored.expiresAt != nil);
        REQUIRE([stored.appVersion isEqualToString:@"tidal-web@1.2.5"]);

        // A due refresh that answers 200 with unchanged fields omitted keeps the session.
        clearZarzDefaults();
        resetGateway();
        gatewayMode = 2;
        NSDate *expiry = [NSDate dateWithTimeIntervalSinceNow:7200];
        storeZarzDefaults(@"tidal", @"tidal-web@1.2.5", @"live-id", @"live-secret",
            expiry, [NSDate dateWithTimeIntervalSinceNow:-60]);
        gateFinished = NO; gateState = nil; gateError = nil;
        SGZarzEnsureSession(@"tidal", @"tidal-web@1.2.5",
            ^(SGZarzSessionState *answer, NSString *error) {
                gateState = answer;
                gateError = error;
                gateFinished = YES;
            });
        pumpUntil(^BOOL { return gateFinished; });
        REQUIRE(gateState != nil && gateError == nil);
        REQUIRE([gateState.sessionID isEqualToString:@"live-id"]);
        REQUIRE([gateState.sessionSecret isEqualToString:@"live-secret"]);
        REQUIRE(fabs([gateState.expiresAt timeIntervalSinceDate:expiry]) < 1);
        REQUIRE(refreshCalls == 1 && bootstrapCalls == 0);
        REQUIRE(gatewayRequests.count == 1);
        NSURLRequest *refreshRequest = gatewayRequests.firstObject;
        REQUIRE([refreshRequest.URL.path isEqualToString:@"/v2/session/refresh"]);
        REQUIRE([refreshRequest.HTTPMethod isEqualToString:@"POST"]);
        REQUIRE([[refreshRequest valueForHTTPHeaderField:@"X-Zarz-Session"] isEqualToString:@"live-id"]);
        REQUIRE([refreshRequest valueForHTTPHeaderField:@"X-Zarz-Signature"].length > 0);
        REQUIRE([[refreshRequest valueForHTTPHeaderField:@"User-Agent"] isEqualToString:
            @"SpotiFLAC-Mobile/tidal-web@1.2.5"]);
        REQUIRE([[refreshRequest valueForHTTPHeaderField:@"Accept"] isEqualToString:@"application/json"]);
        REQUIRE([refreshRequest valueForHTTPHeaderField:@"Origin"] == nil);
        REQUIRE([refreshRequest valueForHTTPHeaderField:@"Authorization"] == nil);
        REQUIRE([refreshRequest valueForHTTPHeaderField:@"X-Turnstile-JWT"] == nil);
        REQUIRE(gatewayBodies.count == 1);
        NSDictionary *refreshBody = [NSJSONSerialization JSONObjectWithData:gatewayBodies.firstObject
            options:0 error:nil];
        REQUIRE([refreshBody isKindOfClass:NSDictionary.class]);
        REQUIRE([refreshBody[@"install_id"] length] > 0);
        stored = SGZarzStoredSession(@"tidal");
        REQUIRE([stored.sessionID isEqualToString:@"live-id"]);
        REQUIRE([stored.sessionSecret isEqualToString:@"live-secret"]);
        REQUIRE(fabs([stored.expiresAt timeIntervalSinceDate:expiry]) < 1);

        // With refresh_after absent, a session inside the last hour refreshes early.
        clearZarzDefaults();
        resetGateway();
        gatewayMode = 4;
        NSDate *shortExpiry = [NSDate dateWithTimeIntervalSinceNow:1800];
        storeZarzDefaults(@"tidal", @"tidal-web@1.2.5", @"skew-id", @"skew-secret",
            shortExpiry, nil);
        gateFinished = NO; gateState = nil; gateError = nil;
        SGZarzEnsureSession(@"tidal", @"tidal-web@1.2.5",
            ^(SGZarzSessionState *answer, NSString *error) {
                gateState = answer;
                gateError = error;
                gateFinished = YES;
            });
        pumpUntil(^BOOL { return gateFinished; });
        REQUIRE(gateState != nil && gateError == nil);
        REQUIRE([gateState.sessionID isEqualToString:@"skew-id"]);
        REQUIRE([gateState.sessionSecret isEqualToString:@"skew-secret"]);
        REQUIRE([gateState.expiresAt timeIntervalSinceDate:NSDate.date] > 6000);
        REQUIRE(refreshCalls == 1 && bootstrapCalls == 0);
        REQUIRE(gatewayRequests.count == 1);

        // A refresh refusal clears the session and runs the full gate again.
        clearZarzDefaults();
        resetGateway();
        gatewayMode = 3;
        gatewayDirectID = @"fallback-id";
        storeZarzDefaults(@"tidal", @"tidal-web@1.2.5", @"stale-id", @"stale-secret",
            [NSDate dateWithTimeIntervalSinceNow:7200], [NSDate dateWithTimeIntervalSinceNow:-60]);
        gateFinished = NO; gateState = nil; gateError = nil;
        SGZarzEnsureSession(@"tidal", @"tidal-web@1.2.5",
            ^(SGZarzSessionState *answer, NSString *error) {
                gateState = answer;
                gateError = error;
                gateFinished = YES;
            });
        pumpUntil(^BOOL { return gateFinished; });
        REQUIRE(gateState != nil && gateError == nil);
        REQUIRE([gateState.sessionID isEqualToString:@"fallback-id"]);
        REQUIRE([gateState.sessionSecret isEqualToString:@"direct-secret"]);
        REQUIRE(refreshCalls == 1 && bootstrapCalls == 1);
        REQUIRE(gatewayRequests.count == 2);
        REQUIRE([gatewayRequests[0].URL.path isEqualToString:@"/v2/session/refresh"]);
        REQUIRE([gatewayRequests[1].URL.path isEqualToString:@"/v2/bootstrap"]);

        // The ticket request signs with the provider's stored session even though the
        // gateway names the provider "tid"/"qbz" in the body.
        clearZarzDefaults();
        resetGateway();
        gatewayMode = 6;
        storeZarzDefaults(@"tidal", @"tidal-web@1.2.5", @"ticket-tidal-id", @"ticket-secret",
            [NSDate dateWithTimeIntervalSinceNow:7200],
            [NSDate dateWithTimeIntervalSinceNow:7000]);
        storeZarzDefaults(@"qobuz", @"qobuz-web@1.2.21", @"ticket-qobuz-id", @"ticket-secret",
            [NSDate dateWithTimeIntervalSinceNow:7200],
            [NSDate dateWithTimeIntervalSinceNow:7000]);
        __block BOOL ticketFinished = NO;
        __block NSString *ticketID = nil;
        __block NSString *ticketError = nil;
        SGZarzDownloadTicket(@"tid", @"resource-hash", @"tidal-web@1.2.5",
            ^(NSString *ticket, NSString *error) {
                ticketID = ticket;
                ticketError = error;
                ticketFinished = YES;
            });
        pumpUntil(^BOOL { return ticketFinished; });
        REQUIRE([ticketID isEqualToString:@"ticket-1"] && ticketError == nil);
        REQUIRE(gatewayRequests.count == 1);
        NSURLRequest *ticketRequest = gatewayRequests.firstObject;
        REQUIRE([ticketRequest.URL.path isEqualToString:@"/v2/tickets"]);
        REQUIRE([[ticketRequest valueForHTTPHeaderField:@"X-Zarz-Session"] isEqualToString:
            @"ticket-tidal-id"]);
        REQUIRE([ticketRequest valueForHTTPHeaderField:@"X-Zarz-Signature"].length > 0);
        NSDictionary *ticketBody = [NSJSONSerialization JSONObjectWithData:gatewayBodies.firstObject
            options:0 error:nil];
        REQUIRE([ticketBody[@"provider"] isEqualToString:@"tid"]);
        REQUIRE([ticketBody[@"resource_hash"] isEqualToString:@"resource-hash"]);

        resetGateway();
        gatewayMode = 6;
        ticketFinished = NO; ticketID = nil; ticketError = nil;
        SGZarzDownloadTicket(@"qbz", @"qobuz-hash", @"qobuz-web@1.2.21",
            ^(NSString *ticket, NSString *error) {
                ticketID = ticket;
                ticketError = error;
                ticketFinished = YES;
            });
        pumpUntil(^BOOL { return ticketFinished; });
        REQUIRE([ticketID isEqualToString:@"ticket-1"] && ticketError == nil);
        REQUIRE(gatewayRequests.count == 1);
        ticketRequest = gatewayRequests.firstObject;
        REQUIRE([[ticketRequest valueForHTTPHeaderField:@"X-Zarz-Session"] isEqualToString:
            @"ticket-qobuz-id"]);
        ticketBody = [NSJSONSerialization JSONObjectWithData:gatewayBodies.firstObject
            options:0 error:nil];
        REQUIRE([ticketBody[@"provider"] isEqualToString:@"qbz"]);
        REQUIRE([ticketBody[@"resource_hash"] isEqualToString:@"qobuz-hash"]);

        // A 401 from a signed request drops the stored session so the gate reruns.
        clearZarzDefaults();
        resetGateway();
        gatewayMode = 5;
        storeZarzDefaults(@"tidal", @"tidal-web@1.2.5", @"expiring-id", @"expiring-secret",
            [NSDate dateWithTimeIntervalSinceNow:7200],
            [NSDate dateWithTimeIntervalSinceNow:7000]);
        __block BOOL signedFinished = NO;
        __block NSInteger signedStatus = 0;
        SGZarzSignedRequest(@"tidal", @"POST", @"/tickets", @{@"x": @1}, nil,
            @"tidal-web@1.2.5", ^(NSInteger status, NSDictionary *json,
                                  NSDictionary *headers, NSError *error) {
                signedStatus = status;
                signedFinished = YES;
            });
        pumpUntil(^BOOL { return signedFinished; });
        REQUIRE(signedStatus == 401);
        stored = SGZarzStoredSession(@"tidal");
        REQUIRE(stored.sessionID == nil && stored.sessionSecret == nil);
        clearZarzDefaults();

        printf("zarz tests passed\n");
    }
    return 0;
}
