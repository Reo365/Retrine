// The challenge solver: the gateway hosts its own challenge page, which renders the
// Turnstile widget, verifies itself with its own Cloudflare cookies and answers its
// verify call with a grant. A hidden WKWebView loads that page and reads the grant
// out of the page's own network answers; a redirect to the callback URL is kept as
// the fallback. No widget is rendered here, so the sitekey never has to match a
// domain of ours.
#import "SGExternalZarzInternal.h"
#import "SGExternalAudioInternal.h"
#import <WebKit/WebKit.h>

static const NSTimeInterval kZarzSolveTimeout = 75;

static NSString *SGZarzGatewayCookies;

NSString *SGZarzGatewayCookieHeader(void) {
    return SGZarzGatewayCookies;
}

// Reads the JSON answers the page's fetches and XHRs produce and posts any grant
// through. The page verifies itself but never navigates to the callback, so the
// network answer is where the grant appears.
static NSString *SGZarzHookScript(void) {
    return @"(function(){"
        @"if (window.__zarzHook) return; window.__zarzHook = true;"
        @"function report(t){ try { window.webkit.messageHandlers.zarzBridge.postMessage(String(t)); } catch(e){} }"
        @"function scan(text){ try { var j = JSON.parse(text);"
        @"if (j && typeof j.grant === 'string' && j.grant.length) report(j.grant); } catch(e){} }"
        @"if (window.fetch) { var of = window.fetch; window.fetch = function(){"
        @"var p = of.apply(this, arguments);"
        @"try { p.then(function(r){ try { r.clone().text().then(scan); } catch(e){} }); } catch(e){}"
        @"return p; }; }"
        @"var oo = XMLHttpRequest.prototype.open; var os = XMLHttpRequest.prototype.send;"
        @"XMLHttpRequest.prototype.open = function(){ return oo.apply(this, arguments); };"
        @"XMLHttpRequest.prototype.send = function(){ var x = this;"
        @"x.addEventListener('load', function(){ try { scan(x.responseText); } catch(e){} });"
        @"return os.apply(this, arguments); };"
        @"})();";
}

// The callback the page is told about: it never follows it (the hook above reads the
// grant first), but the address has to parse for the page to accept the challenge.
static NSString *SGZarzCallbackURL(void) {
    return @"http://127.0.0.1:9/callback?cb_version=v2grant&state=zarz-v2";
}

@interface SGZarzChallengeSolver : NSObject <WKScriptMessageHandler, WKNavigationDelegate>
- (void)solveChallenge:(NSString *)challengeID done:(void (^)(NSString *grant, NSString *error))done;
@end

@implementation SGZarzChallengeSolver {
    WKWebView *_webView;
    void (^_done)(NSString *, NSString *);
    BOOL _finished;
}

- (void)solveChallenge:(NSString *)challengeID done:(void (^)(NSString *, NSString *))done {
    _done = done;
    dispatch_async(dispatch_get_main_queue(), ^{
        WKWebViewConfiguration *config = [WKWebViewConfiguration new];
        config.userContentController = [WKUserContentController new];
        [config.userContentController addScriptMessageHandler:self name:@"zarzBridge"];
        WKUserScript *hook = [[WKUserScript alloc]
            initWithSource:SGZarzHookScript()
            injectionTime:WKUserScriptInjectionTimeAtDocumentStart
            forMainFrameOnly:NO];
        [config.userContentController addUserScript:hook];
        config.websiteDataStore = [WKWebsiteDataStore nonPersistentDataStore];
        self->_webView = [[WKWebView alloc] initWithFrame:CGRectMake(0, 0, 320, 120)
            configuration:config];
        self->_webView.navigationDelegate = self;
        self->_webView.hidden = YES;
        UIWindow *window = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
            if ([scene isKindOfClass:UIWindowScene.class])
                for (UIWindow *candidate in ((UIWindowScene *)scene).windows)
                    if (candidate.isKeyWindow) window = candidate;
        if (!window) {
            [self finishWithGrant:nil];
            return;
        }
        [window addSubview:self->_webView];
        NSString *callback = SGZarzURLEncode(SGZarzCallbackURL());
        NSURL *page = [NSURL URLWithString:[NSString stringWithFormat:
            @"%@/challenge?id=%@&cb=%@", SGZarzBase, challengeID, callback]];
        [self->_webView loadRequest:[NSURLRequest requestWithURL:page
            cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kZarzSolveTimeout * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                if (!self->_finished) [self finishWithGrant:nil];
            });
    });
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action
    decisionHandler:(void (^)(WKNavigationActionPolicy))handler {
    NSURL *url = action.request.URL;
    if ([url.host isEqualToString:@"127.0.0.1"]) {
        NSURLComponents *components = [NSURLComponents componentsWithURL:url
            resolvingAgainstBaseURL:NO];
        for (NSURLQueryItem *item in components.queryItems)
            if ([item.name isEqualToString:@"grant"] && item.value.length) {
                [self finishWithGrant:item.value];
                handler(WKNavigationActionPolicyCancel);
                return;
            }
    }
    handler(WKNavigationActionPolicyAllow);
}

- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation
      withError:(NSError *)error {
    if (!_finished) [self finishWithGrant:nil];
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation
      withError:(NSError *)error {
    if (!_finished) [self finishWithGrant:nil];
}

- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message {
    NSString *grant = [message.body isKindOfClass:NSString.class] ? message.body : nil;
    if (grant.length && !_finished) [self finishWithGrant:grant];
}

- (void)deliverGrant:(NSString *)grant error:(NSString *)error {
    [_webView.configuration.userContentController removeAllScriptMessageHandlers];
    [_webView removeFromSuperview];
    _webView = nil;
    void (^done)(NSString *, NSString *) = _done;
    _done = nil;
    if (grant.length) {
        SGExternalAudioSetStatus(@"Zarz: challenge passed");
        if (done) done(grant, nil);
    } else {
        SGExternalAudioSetStatus(@"Zarz: the challenge page did not return a grant");
        if (done) done(nil, error ?: @"the challenge page did not return a grant");
    }
}

- (void)finishWithGrant:(NSString *)grant {
    if (_finished) return;
    _finished = YES;
    if (!grant.length) {
        [self deliverGrant:nil error:nil];
        return;
    }
    // The challenge page solved Cloudflare in its own browser session; carry that
    // session's gateway cookies into the native exchange (and later signed calls)
    // without ever touching the geeked path's cookie store.
    WKWebView *webView = _webView;
    [webView.configuration.websiteDataStore.httpCookieStore
        getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
            NSMutableArray<NSString *> *parts = [NSMutableArray array];
            for (NSHTTPCookie *cookie in cookies) {
                if (![cookie.domain containsString:@"zarz.moe"]) continue;
                [parts addObject:[NSString stringWithFormat:@"%@=%@", cookie.name, cookie.value]];
            }
            SGZarzGatewayCookies = parts.count
                ? [[parts sortedArrayUsingSelector:@selector(compare:)]
                    componentsJoinedByString:@"; "] : nil;
            dispatch_async(dispatch_get_main_queue(), ^{
                [self deliverGrant:grant error:nil];
            });
        }];
}

@end

static NSRecursiveLock *SGZarzSolverLock(void) {
    static NSRecursiveLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSRecursiveLock new]; });
    return lock;
}

static BOOL SGZarzSolverInFlight;
static NSMutableArray<void (^)(NSString *, NSString *)> *SGZarzSolverWaiters;

void SGZarzChallengeGrant(NSString *challengeID, NSString *appVersion,
                          void (^done)(NSString *_Nullable grant, NSString *_Nullable error)) {
    NSRecursiveLock *lock = SGZarzSolverLock();
    if (!SGZarzSolverWaiters) SGZarzSolverWaiters = [NSMutableArray new];
    [lock lock];
    if (SGZarzSolverInFlight) {
        [SGZarzSolverWaiters addObject:^(NSString *grant, NSString *error) {
            dispatch_async(dispatch_get_main_queue(), ^{ done(grant, error); });
        }];
        [lock unlock];
        return;
    }
    SGZarzSolverInFlight = YES;
    [lock unlock];
    SGZarzChallengeSolver *solver = [SGZarzChallengeSolver new];
    [solver solveChallenge:challengeID done:^(NSString *grant, NSString *error) {
        [lock lock];
        NSMutableArray *waiters = SGZarzSolverWaiters;
        SGZarzSolverWaiters = [NSMutableArray new];
        SGZarzSolverInFlight = NO;
        [lock unlock];
        done(grant, error);
        for (void (^next)(NSString *, NSString *) in waiters) next(grant, error);
    }];
}
