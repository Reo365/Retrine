#import "SGExternalTurnstile.h"
#import "ExternalAudio.h"
#import "SGExternalAudioInternal.h"
#import <WebKit/WebKit.h>

// The sitekey's own domain: the widget refuses to render under any other host (error 110200), while the
// data requests' Origin is the user's setting. Both were checked against the live server.
static NSString *const kTurnstileBase = @"https://monochrome.tf";
static NSString *const kSitekey = @"0x4AAAAAADgxqF6QVMm0GLHH";
static NSString *const kAPIToken = @"amp_29b2lIr4mze4tK-P8QDOxfMZ9anCgJ9_uGTUks3nIyo";
static NSString *const kJWTKey = @"spotifyglass.externalAudio.turnstileJWT";
static NSString *const kJWTExpiryKey = @"spotifyglass.externalAudio.turnstileJWTExpiry";
static const NSTimeInterval kBuffer = 15, kSolveTimeout = 35, kExchangeTimeout = 15;

// The widget's page. `tryRender` waits for the challenge script, renders self-solving, and reports the
// token, or nothing when the widget errored, expired or Cloudflare stalls the solve.
static NSString *SGTurnstileHTML(void) {
    return [NSString stringWithFormat:
        @"<!DOCTYPE html><html><head><meta charset=\"utf-8\"></head>"
        @"<body style=\"margin:0;padding:0\">"
        @"<div id=\"challenge\"></div>"
        @"<script src=\"https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit\" async defer></script>"
        @"<script>"
        @"var attempts = 0, done = false;"
        @"function tryRender() {"
        @"  if (done) return;"
        @"  if (typeof turnstile === 'undefined') {"
        @"    if (++attempts >= 140) { window.webkit.messageHandlers.tsBridge.postMessage(''); return; }"
        @"    setTimeout(tryRender, 200); return;"
        @"  }"
        @"  done = true;"
        @"  try {"
        @"    turnstile.render('#challenge', {"
        @"      sitekey: '%@', action: 'auth', execution: 'execute', appearance: 'always',"
        @"      callback: function(t) { window.webkit.messageHandlers.tsBridge.postMessage(t); },"
        @"      'error-callback': function(e) { window.webkit.messageHandlers.tsBridge.postMessage(''); },"
        @"      'expired-callback': function() { window.webkit.messageHandlers.tsBridge.postMessage(''); }"
        @"    });"
        @"    turnstile.execute('#challenge');"
        @"  } catch(e) { window.webkit.messageHandlers.tsBridge.postMessage(''); }"
        @"}"
        @"tryRender();"
        @"</script></body></html>", kSitekey];
}

static NSString *SGServerPath(NSString *path) {
    NSString *base = SGExternalAudioServerBase();
    return [base hasSuffix:@"/"] ? [base stringByAppendingString:path] : [base stringByAppendingFormat:@"/%@", path];
}

@interface SGExternalTurnstileSolver : NSObject <WKScriptMessageHandler>
- (void)solveWithDone:(void (^)(NSString *jwt, NSString *error))done;
@end

@implementation SGExternalTurnstileSolver {
    WKWebView *_webView;
    void (^_done)(NSString *, NSString *);
    BOOL _finished;
}

- (void)solveWithDone:(void (^)(NSString *, NSString *))done {
    _done = done;
    dispatch_async(dispatch_get_main_queue(), ^{
        WKWebViewConfiguration *config = [WKWebViewConfiguration new];
        config.userContentController = [WKUserContentController new];
        [config.userContentController addScriptMessageHandler:self name:@"tsBridge"];
        config.websiteDataStore = [WKWebsiteDataStore nonPersistentDataStore];
        self->_webView = [[WKWebView alloc] initWithFrame:CGRectMake(0, 0, 320, 120) configuration:config];
        self->_webView.hidden = YES;
        UIWindow *window = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
            if ([scene isKindOfClass:UIWindowScene.class])
                for (UIWindow *candidate in ((UIWindowScene *)scene).windows)
                    if (candidate.isKeyWindow) window = candidate;
        [window addSubview:self->_webView];
        [self->_webView loadHTMLString:SGTurnstileHTML() baseURL:[NSURL URLWithString:kTurnstileBase]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kSolveTimeout * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!self->_finished) [self finishWithToken:nil];
        });
    });
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    NSString *token = [message.body isKindOfClass:NSString.class] ? message.body : nil;
    [self finishWithToken:token.length ? token : nil];
}

- (void)finishWithToken:(NSString *)token {
    if (_finished) return;
    _finished = YES;
    [_webView.configuration.userContentController removeAllScriptMessageHandlers];
    [_webView removeFromSuperview];
    _webView = nil;
    void (^done)(NSString *, NSString *) = _done;
    _done = nil;
    if (token.length) [self exchange:token done:done];
    else {
        SGExternalAudioSetStatus(@"Turnstile: widget did not return a token");
        done(nil, @"the widget did not answer");
    }
}

// The same URLSession the server client uses, and the same User-Agent: the JWT answers only to the
// client that asked for it.
- (void)exchange:(NSString *)token done:(void (^)(NSString *, NSString *))done {
    NSMutableURLRequest *request = [[NSMutableURLRequest alloc]
        initWithURL:[NSURL URLWithString:SGServerPath(@"api/auth/turnstile")]
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:kExchangeTimeout];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:[NSString stringWithFormat:@"Bearer %@", kAPIToken] forHTTPHeaderField:@"Authorization"];
    [request setValue:SGExternalAudioOrigin() forHTTPHeaderField:@"Origin"];
    [request setValue:SGExternalAudioUserAgent() forHTTPHeaderField:@"User-Agent"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{@"turnstile_token": token} options:0 error:nil];
    [[NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
            NSInteger status = ((NSHTTPURLResponse *)response).statusCode ?: -1;
            NSDictionary *body = status == 200 && data
                ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSString *jwt;
            for (NSString *key in @[@"access_token", @"jwt", @"token"])
                if ([body[key] isKindOfClass:NSString.class] && [(NSString *)body[key] length]) jwt = body[key];
            dispatch_async(dispatch_get_main_queue(), ^{
                SGExternalAudioSetStatus(jwt
                    ? @"Turnstile: token exchange succeeded"
                    : [NSString stringWithFormat:@"Turnstile: exchange HTTP %ld (%@)",
                        (long)status, err.localizedDescription ?: @"no token"]);
                done(jwt, jwt ? nil : [NSString stringWithFormat:@"the exchange answered %ld", (long)status]);
            });
        }] resume];
}

@end

double SGExternalTurnstileJWTExpiry(NSString *jwt) {
    NSArray *parts = [jwt componentsSeparatedByString:@"."];
    if (parts.count != 3) return 0;
    NSString *payload = parts[1];
    payload = [payload stringByReplacingOccurrencesOfString:@"-" withString:@"+"];
    payload = [payload stringByReplacingOccurrencesOfString:@"_" withString:@"/"];
    while (payload.length % 4) payload = [payload stringByAppendingString:@"="];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:payload options:0];
    NSDictionary *claims = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return [claims[@"exp"] isKindOfClass:NSNumber.class] ? [claims[@"exp"] doubleValue] : 0;
}

static NSRecursiveLock *SGTurnstileLock(void) {
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSRecursiveLock new]; });
    return lock;
}

// Who is waiting for the one solve in flight, chained so each waiter also answers the next.
static void (^SGTurnstileWaiters)(NSString *, NSString *);
static BOOL SGTurnstileInFlight;

NSString *SGExternalTurnstileCachedJWT(void) {
    NSString *jwt = [NSUserDefaults.standardUserDefaults stringForKey:kJWTKey];
    double expiry = [NSUserDefaults.standardUserDefaults doubleForKey:kJWTExpiryKey];
    return jwt.length && expiry > NSDate.date.timeIntervalSince1970 + kBuffer ? jwt : nil;
}

void SGExternalTurnstileJWT(BOOL forceRefresh, void (^done)(NSString *, NSString *)) {
    if (!forceRefresh) {
        NSString *cached = SGExternalTurnstileCachedJWT();
        if (cached) { done(cached, nil); return; }
    }
    SGExternalAudioSetStatus(@"Turnstile: solving challenge");
    void (^deliver)(NSString *, NSString *) = ^(NSString *jwt, NSString *error) {
        SGTurnstileLock();
        void (^waiters)(NSString *, NSString *) = SGTurnstileWaiters;
        SGTurnstileWaiters = nil;
        SGTurnstileInFlight = NO;
        [SGTurnstileLock() unlock];
        if (waiters) waiters(jwt, error);
    };
    SGTurnstileLock();
    if (SGTurnstileInFlight) {
        void (^previous)(NSString *, NSString *) = SGTurnstileWaiters;
        SGTurnstileWaiters = ^(NSString *jwt, NSString *error) {
            if (previous) previous(jwt, error);
            done(jwt, error);
        };
        [SGTurnstileLock() unlock];
        return;
    }
    SGTurnstileInFlight = YES;
    [SGTurnstileLock() unlock];
    SGExternalTurnstileSolver *solver = [SGExternalTurnstileSolver new];
    [solver solveWithDone:^(NSString *jwt, NSString *error) {
        if (jwt.length) {
            [NSUserDefaults.standardUserDefaults setObject:jwt forKey:kJWTKey];
            [NSUserDefaults.standardUserDefaults setDouble:SGExternalTurnstileJWTExpiry(jwt) forKey:kJWTExpiryKey];
        }
        deliver(jwt, error);
    }];
}
