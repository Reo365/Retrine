// The zarz session core: the per-provider session the signed requests run under,
// the ZARZ-HMAC-V1 signing, and the gate in front of it (bootstrap, the challenge
// page's grant, exchange, refresh). The gateway has no documentation — the shapes
// here are the official extension runtime's, mirrored value for value. Nothing in
// this file touches the geeked path: its own session, keys and URLSession.
#import "SGExternalZarzInternal.h"
#import "SGExternalAudioInternal.h"
#import <CommonCrypto/CommonCrypto.h>
#import <Security/Security.h>

#pragma mark Storage

NSString *SGZarzSessionKey(NSString *provider, NSString *field) {
    return [NSString stringWithFormat:@"spotifyglass.externalAudio.zarz.%@.%@", provider, field];
}

// One install identity shared by every provider session, like the official
// runtime's shared device verification.
static NSString *SGZarzInstallID(void) {
    NSString *install = [NSUserDefaults.standardUserDefaults stringForKey:
        SGZarzSessionKey(@"device", @"installID")];
    if (install.length) return install;
    unsigned char bytes[16];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes) != errSecSuccess)
        arc4random_buf(bytes, sizeof(bytes));
    NSMutableString *hex = [NSMutableString stringWithCapacity:sizeof(bytes) * 2];
    for (NSUInteger i = 0; i < sizeof(bytes); i++) [hex appendFormat:@"%02x", bytes[i]];
    install = [hex copy];
    [NSUserDefaults.standardUserDefaults setObject:install forKey:
        SGZarzSessionKey(@"device", @"installID")];
    return install;
}

static NSString *SGZarzStoredString(NSString *provider, NSString *field) {
    return [NSUserDefaults.standardUserDefaults stringForKey:SGZarzSessionKey(provider, field)];
}

static void SGZarzStoreSession(SGZarzSessionState *state) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    void (^set)(NSString *, NSString *) = ^(NSString *field, NSString *value) {
        NSString *key = SGZarzSessionKey(state.provider, field);
        if (value.length) [defaults setObject:value forKey:key];
        else [defaults removeObjectForKey:key];
    };
    set(@"sessionID", state.sessionID);
    set(@"sessionSecret", state.sessionSecret);
    set(@"appVersion", state.appVersion);
    set(@"expiresAt", state.expiresAt ? SGZarzWriteDate(state.expiresAt) : nil);
    set(@"refreshAfter", state.refreshAfter ? SGZarzWriteDate(state.refreshAfter) : nil);
}

static void SGZarzClearSession(NSString *provider) {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    for (NSString *field in @[@"sessionID", @"sessionSecret", @"appVersion", @"expiresAt", @"refreshAfter"])
        [defaults removeObjectForKey:SGZarzSessionKey(provider, field)];
}

#pragma mark Dates

NSDate *SGZarzParseDate(NSString *text) {
    if (!text.length) return nil;
    static NSDateFormatter *reader;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        reader = [NSDateFormatter new];
        reader.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        reader.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    });
    for (NSString *format in @[@"yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX", @"yyyy-MM-dd'T'HH:mm:ssXXXXX",
                               @"yyyy-MM-dd'T'HH:mm:ss.SSS", @"yyyy-MM-dd'T'HH:mm:ss"]) {
        reader.dateFormat = format;
        NSDate *date = [reader dateFromString:text];
        if (date) return date;
    }
    return nil;
}

NSString *SGZarzWriteDate(NSDate *date) {
    static NSDateFormatter *writer;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        writer = [NSDateFormatter new];
        writer.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        writer.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        writer.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
    });
    return [writer stringFromDate:date];
}

#pragma mark State

SGZarzSessionState *SGZarzStoredSession(NSString *provider) {
    SGZarzSessionState *state = [SGZarzSessionState new];
    state.provider = provider;
    state.sessionID = SGZarzStoredString(provider, @"sessionID");
    state.sessionSecret = SGZarzStoredString(provider, @"sessionSecret");
    state.appVersion = SGZarzStoredString(provider, @"appVersion");
    state.expiresAt = SGZarzParseDate(SGZarzStoredString(provider, @"expiresAt"));
    state.refreshAfter = SGZarzParseDate(SGZarzStoredString(provider, @"refreshAfter"));
    return state;
}

BOOL SGZarzSessionStateValid(SGZarzSessionState *state) {
    return state.sessionID.length && state.sessionSecret.length && state.expiresAt &&
        [state.expiresAt timeIntervalSinceDate:NSDate.date] > 30;
}

@implementation SGZarzSessionState
@end

NSString *SGZarzSessionStatusLine(void) {
    NSMutableArray<NSString *> *parts = [NSMutableArray new];
    for (NSString *provider in @[@"tidal", @"qobuz"]) {
        SGZarzSessionState *state = SGZarzStoredSession(provider);
        if (!SGZarzSessionStateValid(state)) {
            [parts addObject:[NSString stringWithFormat:@"%@: —", provider]];
            continue;
        }
        NSTimeInterval left = [state.expiresAt timeIntervalSinceDate:NSDate.date] / 3600;
        [parts addObject:[NSString stringWithFormat:@"%@: %ldh", provider,
            (long)MAX(1, lround(left))]];
    }
    return [parts componentsJoinedByString:@" · "];
}

#pragma mark Crypto primitives

static NSData *SGZarzSHA256(NSData *data) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

static NSData *SGZarzHMAC(NSData *key, NSData *message) {
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, key.bytes, key.length, message.bytes, message.length, digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

static NSString *SGZarzBase64URL(NSData *data) {
    NSString *text = [data base64EncodedStringWithOptions:0];
    text = [text stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    text = [text stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    while ([text hasSuffix:@"="]) text = [text substringToIndex:text.length - 1];
    return text;
}

static NSString *SGZarzHex(NSData *data) {
    NSMutableString *hex = [NSMutableString stringWithCapacity:data.length * 2];
    const unsigned char *bytes = data.bytes;
    for (NSUInteger i = 0; i < data.length; i++) [hex appendFormat:@"%02x", bytes[i]];
    return hex;
}

NSString *SGZarzTimestamp(NSDate *date) {
    static NSDateFormatter *writer;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        writer = [NSDateFormatter new];
        writer.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        writer.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        writer.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
    });
    return [writer stringFromDate:date];
}

NSString *SGZarzResourceHash(NSString *provider, NSString *type, NSString *id) {
    // The official runtime lowercases the whole resource id; for Qobuz that id is
    // the track's open.qobuz.com URL, not the numeric id.
    NSString *resource = [NSString stringWithFormat:@"%@:%@:%@",
        provider, type ?: @"track", (id ?: @"").lowercaseString];
    return SGZarzHex(SGZarzSHA256([resource dataUsingEncoding:NSUTF8StringEncoding]));
}

// Percent-encodes everything outside the unreserved set — the strictness the
// gateway's query parameters and the challenge callback expect.
NSString *SGZarzURLEncode(NSString *text) {
    static NSCharacterSet *unreserved;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        unreserved = [NSCharacterSet characterSetWithCharactersInString:
            @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    });
    return [text stringByAddingPercentEncodingWithAllowedCharacters:unreserved] ?: @"";
}

NSString *SGZarzSignedPath(NSString *path) {
    NSString *clean = path ?: @"";
    NSRange cut = [clean rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithCharactersInString:@"?#"]];
    if (cut.location != NSNotFound) clean = [clean substringToIndex:cut.location];
    if (![clean hasPrefix:@"/"]) clean = [@"/" stringByAppendingString:clean];
    return [NSString stringWithFormat:@"/v2%@", clean];
}

static NSString *SGZarzRequestUserAgent(NSString *appVersion) {
    return [NSString stringWithFormat:@"%@/%@", SGZarzClientName,
        appVersion.length ? appVersion : SGZarzTidalAppVersion];
}

NSDictionary *SGZarzSignedHeaders(NSString *method, NSString *path, NSData *body,
                                  NSString *sessionID, NSString *sessionSecret,
                                  NSString *appVersion, NSString *timestamp, NSString *nonce) {
    NSString *bodyHash = SGZarzHex(SGZarzSHA256(body ?: [NSData data]));
    NSInteger window = (NSInteger)(NSDate.date.timeIntervalSince1970 / 300);
    NSDate *stamped = SGZarzParseDate(timestamp);
    if (stamped) window = (NSInteger)(stamped.timeIntervalSince1970 / 300);
    NSString *rollingKey = SGZarzBase64URL(SGZarzHMAC(
        [sessionSecret dataUsingEncoding:NSUTF8StringEncoding],
        [[NSString stringWithFormat:@"%ld:%@", (long)window, sessionID]
            dataUsingEncoding:NSUTF8StringEncoding]));
    NSString *input = [@[ @"ZARZ-HMAC-V1", method, path, @"", bodyHash, timestamp, nonce,
        sessionID, appVersion, SGZarzPlatform ] componentsJoinedByString:@"\n"];
    NSString *signature = SGZarzBase64URL(SGZarzHMAC(
        [rollingKey dataUsingEncoding:NSUTF8StringEncoding],
        [input dataUsingEncoding:NSUTF8StringEncoding]));
    return @{@"X-Zarz-Session": sessionID,
             @"X-Zarz-Timestamp": timestamp,
             @"X-Zarz-Nonce": nonce,
             @"X-Zarz-Body-Sha256": bodyHash,
             @"X-Zarz-Signature": signature,
             @"X-Zarz-App-Version": appVersion,
             @"X-Zarz-Platform": SGZarzPlatform};
}

NSDictionary<NSString *, NSString *> *SGZarzRequestHeaders(NSString *method, NSString *path,
    NSData *_Nullable body, NSDictionary *_Nullable extraHeaders,
    NSString *sessionID, NSString *sessionSecret, NSString *appVersion,
    NSString *timestamp, NSString *nonce, NSString *_Nullable cookie) {
    NSMutableDictionary<NSString *, NSString *> *headers = [@{
        @"Accept": @"application/json",
        @"Accept-Encoding": @"gzip",
        @"User-Agent": SGZarzRequestUserAgent(appVersion),
    } mutableCopy];
    if (cookie.length) headers[@"Cookie"] = cookie;
    [headers addEntriesFromDictionary:SGZarzSignedHeaders(method.uppercaseString,
        SGZarzSignedPath(path), body, sessionID, sessionSecret, appVersion, timestamp, nonce)];
    if (body) headers[@"Content-Type"] = @"application/json";
    for (NSString *key in extraHeaders)
        if (extraHeaders[key]) headers[key] = extraHeaders[key];
    return headers;
}

#pragma mark Transport

NSURLSession *SGZarzURLSession(void) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        config.HTTPShouldSetCookies = NO;
        config.timeoutIntervalForRequest = 30;
        // The signed requests go one at a time; the media segments may run a few wide.
        config.HTTPMaximumConnectionsPerHost = 6;
        session = [NSURLSession sessionWithConfiguration:config];
    });
    return session;
}

static NSString *SGZarzNonce(void) {
    unsigned char bytes[12];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes) != errSecSuccess)
        arc4random_buf(bytes, sizeof(bytes));
    return SGZarzHex([NSData dataWithBytes:bytes length:sizeof(bytes)]);
}

// The gateway names providers "tid"/"qbz" in ticket bodies and resource ids,
// while the stored sessions are keyed "tidal"/"qobuz". Accept either spelling
// at the signing boundary so a ticket never looks for a session that cannot exist.
static NSString *SGZarzSessionProvider(NSString *provider) {
    if ([provider isEqualToString:@"tid"]) return @"tidal";
    if ([provider isEqualToString:@"qbz"]) return @"qobuz";
    return provider;
}

void SGZarzSignedRequest(NSString *provider, NSString *method, NSString *path,
                         NSDictionary *_Nullable body, NSDictionary *_Nullable extraHeaders,
                         NSString *appVersion,
                         void (^done)(NSInteger status, NSDictionary *_Nullable json,
                                      NSDictionary *_Nullable headers, NSError *_Nullable error)) {
    NSString *sessionProvider = SGZarzSessionProvider(provider);
    SGZarzSessionState *state = SGZarzStoredSession(sessionProvider);
    if (!SGZarzSessionStateValid(state)) {
        if (done) done(-1, nil, nil, [NSError errorWithDomain:@"SGZarz" code:1 userInfo:
            @{NSLocalizedDescriptionKey: @"no live session to sign with"}]);
        return;
    }
    NSData *data = body ? [NSJSONSerialization dataWithJSONObject:body options:0 error:nil] : nil;
    NSDictionary *headers = SGZarzRequestHeaders(method, path, data, extraHeaders,
        state.sessionID, state.sessionSecret, appVersion,
        SGZarzTimestamp(NSDate.date), SGZarzNonce(), SGZarzGatewayCookieHeader());
    NSTimeInterval timeout = [path hasPrefix:@"/tickets"] ? 20 : 40;
    NSMutableURLRequest *request = [[NSMutableURLRequest alloc]
        initWithURL:[NSURL URLWithString:[SGZarzBase stringByAppendingString:path]]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout];
    request.HTTPMethod = method.uppercaseString;
    // The gateway verifies this fingerprint, so it is set exactly, headers and all.
    for (NSString *key in headers) [request setValue:headers[key] forHTTPHeaderField:key];
    if (data) request.HTTPBody = data;
    [[SGZarzURLSession() dataTaskWithRequest:request
        completionHandler:^(NSData *payload, NSURLResponse *response, NSError *error) {
            NSInteger status = ((NSHTTPURLResponse *)response).statusCode ?: -1;
            NSDictionary *json = nil;
            if (payload.length) {
                id parsed = [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil];
                if ([parsed isKindOfClass:NSDictionary.class]) json = parsed;
            }
            NSDictionary *responseHeaders = ((NSHTTPURLResponse *)response).allHeaderFields ?: @{};
            if (status == 401 || status == 428) SGZarzClearSession(sessionProvider);
            if (done) done(status, json, responseHeaders, error);
        }] resume];
}

static NSTimeInterval SGZarzTicketBlockedUntil;

// The gateway blocks by IP on a long Retry-After; remember it briefly so the next
// song does not spend another ticket asking while the refusal still stands.
static NSTimeInterval SGZarzRetryAfterSeconds(NSDictionary *headers) {
    for (id key in headers) {
        if (![[key description].lowercaseString isEqualToString:@"retry-after"]) continue;
        id value = headers[key];
        NSTimeInterval seconds = [value isKindOfClass:NSNumber.class]
            ? [value doubleValue] : [NSString stringWithFormat:@"%@", value].doubleValue;
        if (seconds > 0) return seconds;
    }
    return 0;
}

void SGZarzDownloadTicket(NSString *provider, NSString *resourceHash, NSString *appVersion,
                          void (^done)(NSString *_Nullable, NSString *_Nullable)) {
    NSTimeInterval remaining = SGZarzTicketBlockedUntil - NSDate.date.timeIntervalSince1970;
    if (remaining > 0) {
        if (done) done(nil, [NSString stringWithFormat:
            @"the ticket service asked for a %.0f s pause", ceil(remaining)]);
        return;
    }
    SGZarzSignedRequest(provider, @"POST", @"/tickets", @{
        @"capability": @"download_ticket",
        @"provider": provider,
        @"resource_hash": resourceHash,
    }, nil, appVersion, ^(NSInteger status, NSDictionary *json, NSDictionary *headers, NSError *error) {
        NSString *ticket = [NSString stringWithFormat:@"%@", json[@"ticket_id"] ?: json[@"ticket"] ?: @""];
        if (status == 200 && ticket.length) {
            if (done) done(ticket, nil);
            return;
        }
        if (status == 429 || status == 503) {
            NSTimeInterval wait = SGZarzRetryAfterSeconds(headers);
            if (wait <= 0) wait = 60;
            SGZarzTicketBlockedUntil = NSDate.date.timeIntervalSince1970 + MIN(wait, 900);
        }
        NSString *detail = [NSString stringWithFormat:@"%@", json[@"error"] ?: @""];
        if (!detail.length && error) detail = error.localizedDescription ?: @"";
        if (done) done(nil, [NSString stringWithFormat:@"the ticket was refused (%ld%@)",
            (long)status, detail.length ? [NSString stringWithFormat:@", %@)", detail] : @")"]);
    });
}

static NSString *SGZarzStringOrNil(id value) {
    return [value isKindOfClass:NSString.class] && [value length] ? value : nil;
}

#pragma mark Gate

static NSRecursiveLock *SGZarzGateLock(void) {
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSRecursiveLock new]; });
    return lock;
}

// Who waits for one solve, per provider — the sessions never mix, so neither do
// their queues.
static NSMutableDictionary<NSString *, NSMutableArray<void (^)(SGZarzSessionState *_Nullable,
    NSString *_Nullable)> *> *SGZarzWaiters;
static NSMutableSet<NSString *> *SGZarzInFlight;

static void SGZarzDeliver(NSString *provider, void (^done)(SGZarzSessionState *, NSString *),
                          SGZarzSessionState *state, NSString *error) {
    NSMutableArray *waiters = nil;
    [SGZarzGateLock() lock];
    if (!SGZarzWaiters) SGZarzWaiters = [NSMutableDictionary new];
    waiters = SGZarzWaiters[provider];
    SGZarzWaiters[provider] = [NSMutableArray new];
    [SGZarzInFlight removeObject:provider];
    [SGZarzGateLock() unlock];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (done) done(state, error);
        for (void (^next)(SGZarzSessionState *, NSString *) in waiters) next(state, error);
    });
}

// The gate's body: bootstrap, the challenge page's grant, exchange. Called only by
// the gate runner, never re-enters SGZarzEnsureSession.
static void SGZarzRunGate(NSString *provider, NSString *appVersion,
                          void (^deliver)(SGZarzSessionState *, NSString *)) {
    NSString *installID = SGZarzInstallID();
    NSMutableURLRequest *bootstrap = [[NSMutableURLRequest alloc]
        initWithURL:[NSURL URLWithString:[NSString stringWithFormat:
            @"%@/bootstrap?install_id=%@&app_version=%@", SGZarzBase, installID,
            SGZarzURLEncode(appVersion)]]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
    [bootstrap setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [bootstrap setValue:@"gzip" forHTTPHeaderField:@"Accept-Encoding"];
    [bootstrap setValue:SGZarzRequestUserAgent(appVersion) forHTTPHeaderField:@"User-Agent"];
    SGExternalAudioSetStatus(@"Zarz: starting verification");
    [[SGZarzURLSession() dataTaskWithRequest:bootstrap
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = ((NSHTTPURLResponse *)response).statusCode ?: -1;
            NSDictionary *json = data.length
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if (![json isKindOfClass:NSDictionary.class]) json = nil;
            // A bootstrap for an already verified install can answer with a session
            // directly (the reference runtime accepts this path before the challenge).
            NSString *directID = SGZarzStringOrNil(json[@"session_id"]);
            NSString *directSecret = SGZarzStringOrNil(json[@"session_secret"]);
            if (status == 200 && directID.length && directSecret.length) {
                SGZarzSessionState *state = [SGZarzSessionState new];
                state.provider = provider;
                state.appVersion = appVersion;
                state.sessionID = directID;
                state.sessionSecret = directSecret;
                state.expiresAt = SGZarzParseDate(SGZarzStringOrNil(json[@"expires_at"]));
                state.refreshAfter = SGZarzParseDate(SGZarzStringOrNil(json[@"refresh_after"]));
                if (state.expiresAt) {
                    SGZarzStoreSession(state);
                    SGExternalAudioSetStatus(@"Zarz: session verified");
                    deliver(state, nil);
                    return;
                }
            }
            NSString *challengeID = SGZarzStringOrNil(json[@"challenge_id"]);
            if (status != 200 || !challengeID.length) {
                deliver(nil, [NSString stringWithFormat:
                    @"the gateway refused the bootstrap (%ld)", (long)status]);
                return;
            }
            SGExternalAudioSetStatus(@"Zarz: solving the challenge page");
            SGZarzChallengeGrant(challengeID, appVersion, ^(NSString *grant, NSString *grantError) {
                if (!grant.length) {
                    deliver(nil, grantError ?: @"the challenge page did not answer");
                    return;
                }
                NSMutableURLRequest *exchange = [[NSMutableURLRequest alloc]
                    initWithURL:[NSURL URLWithString:
                        [SGZarzBase stringByAppendingString:@"/session/exchange"]]
                    cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
                exchange.HTTPMethod = @"POST";
                [exchange setValue:@"application/json" forHTTPHeaderField:@"Accept"];
                [exchange setValue:@"gzip" forHTTPHeaderField:@"Accept-Encoding"];
                [exchange setValue:SGZarzRequestUserAgent(appVersion) forHTTPHeaderField:@"User-Agent"];
                [exchange setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
                NSString *cookieHeader = SGZarzGatewayCookieHeader();
                if (cookieHeader.length) [exchange setValue:cookieHeader forHTTPHeaderField:@"Cookie"];
                exchange.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{
                    @"grant": grant,
                    @"install_id": installID,
                    @"app_version": appVersion,
                    @"platform": SGZarzPlatform,
                } options:0 error:nil];
                [[SGZarzURLSession() dataTaskWithRequest:exchange
                    completionHandler:^(NSData *payload, NSURLResponse *reply, NSError *exchangeError) {
                        NSInteger exchangeStatus = ((NSHTTPURLResponse *)reply).statusCode ?: -1;
                        NSDictionary *answer = payload.length
                            ? [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil] : nil;
                        if (![answer isKindOfClass:NSDictionary.class]) answer = nil;
                        SGZarzSessionState *state = [SGZarzSessionState new];
                        state.provider = provider;
                        state.appVersion = appVersion;
                        state.sessionID = [NSString stringWithFormat:@"%@", answer[@"session_id"] ?: @""];
                        state.sessionSecret = [NSString stringWithFormat:@"%@", answer[@"session_secret"] ?: @""];
                        state.expiresAt = SGZarzParseDate(
                            [NSString stringWithFormat:@"%@", answer[@"expires_at"] ?: @""] ?: @"");
                        state.refreshAfter = SGZarzParseDate(
                            [NSString stringWithFormat:@"%@", answer[@"refresh_after"] ?: @""] ?: @"");
                        if (exchangeStatus == 200 && state.sessionID.length && state.sessionSecret.length) {
                            SGZarzStoreSession(state);
                            SGExternalAudioSetStatus(@"Zarz: session verified");
                            deliver(state, nil);
                            return;
                        }
                        SGExternalAudioSetStatus([NSString stringWithFormat:
                            @"Zarz: the session exchange answered %ld", (long)exchangeStatus]);
                        deliver(nil, [NSString stringWithFormat:
                            @"the session exchange answered %ld", (long)exchangeStatus]);
                    }] resume];
            });
        }] resume];
}

void SGZarzEnsureSession(NSString *provider, NSString *appVersion,
                         void (^done)(SGZarzSessionState *_Nullable, NSString *_Nullable)) {
    if (!done) return;
    void (^deliver)(SGZarzSessionState *, NSString *) =
        ^(SGZarzSessionState *state, NSString *error) {
            SGZarzDeliver(provider, done, state, error);
        };

    NSMutableArray *waiters = nil;
    [SGZarzGateLock() lock];
    if (!SGZarzWaiters) {
        SGZarzWaiters = [NSMutableDictionary new];
        SGZarzInFlight = [NSMutableSet new];
    }
    if ([SGZarzInFlight containsObject:provider]) {
        waiters = SGZarzWaiters[provider];
        if (!waiters) waiters = SGZarzWaiters[provider] = [NSMutableArray new];
        [waiters addObject:^(SGZarzSessionState *state, NSString *error) {
            dispatch_async(dispatch_get_main_queue(), ^{ done(state, error); });
        }];
        [SGZarzGateLock() unlock];
        return;
    }
    [SGZarzInFlight addObject:provider];
    [SGZarzGateLock() unlock];

    SGZarzSessionState *state = SGZarzStoredSession(provider);
    state.provider = provider;
    if (SGZarzSessionStateValid(state) && state.appVersion.length
        && ![state.appVersion isEqualToString:appVersion]) {
        SGZarzClearSession(provider);
        state = SGZarzStoredSession(provider);
        state.provider = provider;
    }
    state.appVersion = appVersion;
    if (SGZarzSessionStateValid(state)) {
        // Prefer the gateway's refresh_after; when it is absent, refresh an hour
        // before expiry like the reference runtime's default skew.
        NSDate *refresh = state.refreshAfter;
        BOOL due = refresh
            ? [refresh timeIntervalSinceDate:NSDate.date] <= 0
            : [state.expiresAt timeIntervalSinceDate:NSDate.date] <= 3600;
        if (!due) {
            deliver(state, nil);
            return;
        }
        // Past the gateway's refresh point: extend without re-verifying. A refusal
        // falls through to the full gate.
        void (^refreshDone)(NSInteger, NSDictionary *, NSDictionary *, NSError *) =
            ^(NSInteger status, NSDictionary *json, NSDictionary *headers, NSError *error) {
                SGZarzSessionState *fresh = SGZarzStoredSession(provider);
                fresh.provider = provider;
                fresh.appVersion = appVersion;
                NSString *newID = [json[@"session_id"] isKindOfClass:NSString.class]
                    && [json[@"session_id"] length] ? json[@"session_id"] : nil;
                NSString *detail = [json[@"error"] isKindOfClass:NSString.class] ? json[@"error"] : nil;
                if (!detail.length && [json[@"detail"] isKindOfClass:NSString.class])
                    detail = json[@"detail"];
                if (status == 200 && !detail.length) {
                    // Refresh answers may omit unchanged fields (like the reference
                    // runtime's `data.get("session_id", self.session_id)`), so keep
                    // the stored values when an answer leaves one out.
                    if (newID.length) fresh.sessionID = newID;
                    if ([json[@"session_secret"] isKindOfClass:NSString.class]
                        && [json[@"session_secret"] length])
                        fresh.sessionSecret = json[@"session_secret"];
                    NSDate *expires = SGZarzParseDate(
                        [json[@"expires_at"] isKindOfClass:NSString.class] ? json[@"expires_at"] : nil);
                    if (expires) fresh.expiresAt = expires;
                    NSDate *refresh = SGZarzParseDate(
                        [json[@"refresh_after"] isKindOfClass:NSString.class] ? json[@"refresh_after"] : nil);
                    if (refresh) fresh.refreshAfter = refresh;
                    if (SGZarzSessionStateValid(fresh)) {
                        SGZarzStoreSession(fresh);
                        deliver(fresh, nil);
                        return;
                    }
                }
                SGZarzClearSession(provider);
                SGZarzRunGate(provider, appVersion, deliver);
            };
        SGZarzSignedRequest(provider, @"POST", @"/session/refresh",
            @{@"install_id": SGZarzInstallID()}, nil, appVersion, refreshDone);
        return;
    }
    SGZarzRunGate(provider, appVersion, deliver);
}
