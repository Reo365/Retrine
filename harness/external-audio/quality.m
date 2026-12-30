// External audio server requests: only the selected lossless ladder is asked for, and a lossy
// answer below Spotify's own stream is skipped rather than played.
#import <Foundation/Foundation.h>
#import <stdlib.h>
#import "Shared/ExternalAudio/ExternalAudio.h"
#import "Shared/ExternalAudio/SGExternalGeeked.h"
#import "Shared/ExternalAudio/SGExternalAudioInternal.h"
#import "Shared/ExternalAudio/SGExternalTurnstile.h"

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

static NSMutableArray<NSString *> *requests;
static NSInteger mode;   // 0: 404 everything; 1: HIGH for Hi-Res, LOSSLESS for Lossless

void SGExternalAudioSetStatus(NSString *status) {}
NSString *SGExternalAudioServerBase(void) { return SGExternalAudioDefaultServer; }
NSString *SGExternalAudioOrigin(void) { return SGExternalAudioDefaultOrigin; }
NSString *SGExternalAudioUserAgent(void) { return @"harness"; }
NSString *SGExternalAudioStatus(void) { return nil; }
NSInteger SGInt(NSString *key, NSInteger fallback) { return fallback; }
void SGExternalTurnstileJWT(BOOL forceRefresh,
                            void (^done)(NSString *_Nullable jwt, NSString *_Nullable error)) {
    done(@"test-jwt", nil);
}
NSString *SGExternalTurnstileCachedJWT(void) { return @"test-jwt"; }

@interface ExternalQualityProtocol : NSURLProtocol
@end

@implementation ExternalQualityProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    return [request.URL.host isEqualToString:@"music-api.geeked.wtf"];
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)stopLoading {}
- (void)startLoading {
    NSURLComponents *components = [NSURLComponents componentsWithURL:self.request.URL resolvingAgainstBaseURL:NO];
    NSString *quality = nil;
    for (NSURLQueryItem *item in components.queryItems)
        if ([item.name isEqualToString:@"quality"]) quality = item.value;
    @synchronized (requests) { [requests addObject:quality ?: @""]; }
    NSInteger status = 404;
    NSDictionary *body = @{@"detail": @"no lossless item"};
    if (mode == 1 && [quality isEqualToString:@"HI_RES_LOSSLESS"]) {
        status = 200;
        body = @{@"data": @{@"track": @{@"title": @"Test Song", @"duration_ms": @180000},
            @"playback": @[@{@"url": @"https://cdn.example/lossy", @"kind": @"audio",
                @"delivery": @"direct", @"quality": @"HIGH"}]}};
    } else if (mode == 1 && [quality isEqualToString:@"LOSSLESS"]) {
        status = 200;
        body = @{@"data": @{@"track": @{@"title": @"Test Song", @"duration_ms": @180000},
            @"playback": @[@{@"url": @"https://cdn.example/lossless", @"kind": @"audio",
                @"delivery": @"direct", @"quality": @"LOSSLESS"}]}};
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
        statusCode:status HTTPVersion:@"HTTP/1.1" headerFields:@{@"Content-Type": @"application/json"}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:data ?: [NSData data]];
    [self.client URLProtocolDidFinishLoading:self];
}
@end

static void runFetch(NSInteger quality, SGExternalStream **outStream, NSString **outError) {
    __block BOOL finished = NO;
    __block SGExternalStream *stream = nil;
    __block NSString *error = nil;
    SGExternalFetchStream(@"Test Song", @"Test Artist", @"", @"", 180, quality,
        ^(SGExternalStream *answer, NSString *why) {
            stream = answer;
            error = why;
            finished = YES;
        });
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!finished && deadline.timeIntervalSinceNow > 0)
        [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    REQUIRE(finished);
    if (outStream) *outStream = stream;
    if (outError) *outError = error;
}

// The chain walks the stored ladder, so each test writes the ladder it means to walk.
static void setLadder(NSArray<NSString *> *rungs) {
    [NSUserDefaults.standardUserDefaults setObject:rungs
        forKey:@"spotifyglass.externalAudio.ladder"];
}

static BOOL onlyAllowedQualities(void) {
    NSSet<NSString *> *allowed = [NSSet setWithObjects:@"DOLBY_ATMOS", @"DOLBY_ATMOS_EAC3_HIGH",
        @"HI_RES_LOSSLESS", @"LOSSLESS", nil];
    for (NSString *quality in requests)
        if (![allowed containsObject:quality]) return NO;
    return YES;
}

int main(void) {
    @autoreleasepool {
        requests = [NSMutableArray array];
        [NSURLProtocol registerClass:[ExternalQualityProtocol class]];
        mode = 0;

        // Preferred lossless only: no lossy fallback is ever asked of the server.
        setLadder(@[@"LOSSLESS"]);
        [requests removeAllObjects];
        runFetch(SGExternalAudioQualityLossless, NULL, NULL);
        REQUIRE(requests.count == 3);
        REQUIRE([requests[0] isEqualToString:@"LOSSLESS"]);
        REQUIRE(onlyAllowedQualities());

        // The chain walks one rung at a time: every candidate is asked under hi-res
        // before any of them is asked under lossless.
        setLadder(@[@"HI_RES_LOSSLESS", @"LOSSLESS"]);
        [requests removeAllObjects];
        runFetch(SGExternalAudioQualityHiResLossless, NULL, NULL);
        REQUIRE(requests.count == 6);
        REQUIRE([requests[0] isEqualToString:@"HI_RES_LOSSLESS"]);
        REQUIRE([requests[2] isEqualToString:@"HI_RES_LOSSLESS"]);
        REQUIRE([requests[3] isEqualToString:@"LOSSLESS"]);
        REQUIRE([requests[5] isEqualToString:@"LOSSLESS"]);
        REQUIRE(onlyAllowedQualities());

        setLadder(@[@"DOLBY_ATMOS", @"DOLBY_ATMOS_EAC3_HIGH", @"HI_RES_LOSSLESS", @"LOSSLESS"]);
        [requests removeAllObjects];
        runFetch(SGExternalAudioQualityDolbyAtmos, NULL, NULL);
        REQUIRE(requests.count == 12);
        REQUIRE([requests[0] isEqualToString:@"DOLBY_ATMOS"]);
        REQUIRE([requests[3] isEqualToString:@"DOLBY_ATMOS_EAC3_HIGH"]);
        REQUIRE([requests[6] isEqualToString:@"HI_RES_LOSSLESS"]);
        REQUIRE([requests[9] isEqualToString:@"LOSSLESS"]);
        REQUIRE(onlyAllowedQualities());

        // A server answer marked lossy below Spotify is skipped for the next lossless tier.
        mode = 1;
        setLadder(@[@"HI_RES_LOSSLESS", @"LOSSLESS"]);
        [requests removeAllObjects];
        SGExternalStream *stream = nil;
        NSString *error = nil;
        runFetch(SGExternalAudioQualityHiResLossless, &stream, &error);
        REQUIRE(stream != nil && error == nil);
        REQUIRE([stream.quality isEqualToString:@"LOSSLESS"]);
        // every hi-res candidate answers below-Spotify and is skipped, so the rung is
        // left to the lossless one: three candidates under hi-res, one under lossless
        REQUIRE([requests isEqual:(@[@"HI_RES_LOSSLESS", @"HI_RES_LOSSLESS",
            @"HI_RES_LOSSLESS", @"LOSSLESS"])]);
    }
    return 0;
}
