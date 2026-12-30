// Shared inside the zarz source only: the constants, keys and declarations the zarz
// client, its session core and the challenge solver agree on. Nothing here reaches
// the geeked path — the two sources share no state, keys or headers.
#import <Foundation/Foundation.h>
#import "ExternalAudio.h"

NS_ASSUME_NONNULL_BEGIN

// The community gateway and the version identity its official extension runtime asks
// with. The challenge page renders the Turnstile widget itself, so the solver loads
// that page rather than rendering its own. The app versions ride the extension
// manifests (Mornye's registry.json); bump them together with the request shapes
// they sign, or the gateway starts refusing the whole source.
#define SGZarzBase @"https://api.zarz.moe/v2"
#define SGZarzTidalAppVersion @"tidal-web@1.2.5"
#define SGZarzQobuzAppVersion @"qobuz-web@1.2.21"
#define SGZarzPlatform @"extension"
#define SGZarzClientName @"SpotiFLAC-Mobile"

// The sources the chain asks, in the order they are asked — the same drag-to-order
// model the lyrics and artwork sources use. A key left out of the array is off; the
// first read carries the old zarz switch and priority over.
#define SGKeyExternalAudioSources @"spotifyglass.externalAudio.sources"
NSArray<NSString *> *SGExternalAudioSourcesRead(void);
void SGExternalAudioSourcesWrite(NSArray<NSString *> *keys);

// The switches that gate the speed work: fetching the next track while one plays,
// holding the downloads to Wi-Fi, and keeping the metered kind to the 320 tier.
#define SGKeyExternalAudioPrefetch @"spotifyglass.externalAudio.prefetch"
#define SGKeyExternalAudioWiFiOnly @"spotifyglass.externalAudio.wifiOnly"
#define SGKeyExternalAudioCellular320 @"spotifyglass.externalAudio.cellular320"

// The quality rungs, ordered (and on/off) from the quality page — the chain walks
// them rung by rung across the sources. Carries the retired quality pick over.
#define SGKeyExternalAudioLadder @"spotifyglass.externalAudio.ladder"
NSArray<NSString *> *SGExternalAudioLadderRead(void);
void SGExternalAudioLadderWrite(NSArray<NSString *> *keys);
// The chip's transient pick: the next fetch starts at this rung, ahead of the stored
// order, without rewriting the order itself. A settings edit clears it.
void SGExternalChainSetRungOverride(NSString *_Nullable rung);
NSString *_Nullable SGExternalChainRungOverride(void);

// The chain's zarz hook: SGExternalZarz installs its fetcher at load, so a build
// without the zarz sources (the harnesses) leaves the hook empty and the chain never
// asks it. The chain walks the quality ladder itself and asks each source for one
// rung at a time (geeked's Atmos, then zarz's, then geeked's hi-res...), so the
// fetcher takes the rung it is asked for. The chain answers the settings row too,
// with the source order the coordinator keys the cache by.
typedef void (^SGZarzFetchBlock)(NSString *title, NSString *artist, NSString *album,
    NSString *isrc, NSInteger durationSeconds, NSInteger quality, NSString *tier,
    void (^done)(SGExternalStream *_Nullable stream, NSString *_Nullable error));
void SGExternalChainSetZarzFetcher(SGZarzFetchBlock _Nullable fetcher);
SGZarzFetchBlock SGExternalChainZarzFetcher(void);
NSArray<NSString *> *SGExternalSourceOrder(void);

// Per-provider session storage. The provider tags are "tidal" and "qobuz".
NSString *SGZarzSessionKey(NSString *provider, NSString *field);

// One provider's live session, exactly what the gateway's exchange answers with.
@interface SGZarzSessionState : NSObject
@property (nonatomic, copy) NSString *provider;    // "tidal" | "qobuz"
@property (nonatomic, copy) NSString *appVersion;  // the manifest version it answers as
@property (nonatomic, copy) NSString *sessionID;
@property (nonatomic, copy) NSString *sessionSecret;
@property (nonatomic, strong, nullable) NSDate *expiresAt;
@property (nonatomic, strong, nullable) NSDate *refreshAfter;
@end

// Reads the persisted session for `provider` (nil fields when none was stored).
SGZarzSessionState *SGZarzStoredSession(NSString *provider);
// True when the state carries id, secret and an unexpired date.
BOOL SGZarzSessionStateValid(SGZarzSessionState *state);
// One line for the settings row: how each provider's session stands ("tidal: 2h · qobuz: —").
NSString *SGZarzSessionStatusLine(void);

// RFC3339 dates the gateway stamps, read and written.
NSDate *_Nullable SGZarzParseDate(NSString *text);
NSString *SGZarzWriteDate(NSDate *date);

// The zarz URLSession: an ephemeral store of its own, so nothing of Spotify's or
// geeked's (cookies, cache, credentials) reaches the gateway or comes back.
NSURLSession *SGZarzURLSession(void);

// Runs the whole gate for `provider` when needed (bootstrap, the challenge page,
// exchange, refresh) and answers with a usable session, or nil with *error. Serial
// per provider: waiters queue onto the solve in flight. `done` on the main queue.
void SGZarzEnsureSession(NSString *provider, NSString *appVersion,
                         void (^done)(SGZarzSessionState *_Nullable state,
                                      NSString *_Nullable error));

// Signs and sends one gateway request under `provider`'s session. `path` starts with
// "/"; the signature covers the "/v2"-joined path. `body` is nil for GETs. `done`
// on the session's callback queue with the parsed JSON (nil when it was not JSON).
void SGZarzSignedRequest(NSString *provider, NSString *method, NSString *path,
                         NSDictionary *_Nullable body, NSDictionary *_Nullable extraHeaders,
                         NSString *appVersion,
                         void (^done)(NSInteger status, NSDictionary *_Nullable json,
                                      NSDictionary *_Nullable headers, NSError *_Nullable error));

// Mints one download ticket for `resourceHash` under `provider`'s session.
void SGZarzDownloadTicket(NSString *provider, NSString *resourceHash, NSString *appVersion,
                          void (^done)(NSString *_Nullable ticketID, NSString *_Nullable error));

// The signing inputs, exposed for the harness's known-answer vectors: `date` and
// `nonce` are normally the current time and fresh random bytes. `SGZarzSignedPath`
// is the "/v2"-joined path the signature covers — the query string is stripped the
// way the runtime's urlparse(...).path strips it before signing.
NSString *SGZarzTimestamp(NSDate *date);
NSString *SGZarzResourceHash(NSString *provider, NSString *type, NSString *id);
NSString *SGZarzSignedPath(NSString *path);
NSDictionary *SGZarzSignedHeaders(NSString *method, NSString *path, NSData *_Nullable body,
                                  NSString *sessionID, NSString *sessionSecret,
                                  NSString *appVersion, NSString *timestamp, NSString *nonce);
// The complete header set of one signed request: the gateway fingerprint, the seven
// X-Zarz-* headers, the cookie from the challenge webview and any extra headers. The
// path is signed without its query string. Exposed so a harness can check the header
// separation from geeked without sending a request.
NSDictionary<NSString *, NSString *> *SGZarzRequestHeaders(NSString *method, NSString *path,
    NSData *_Nullable body, NSDictionary *_Nullable extraHeaders,
    NSString *sessionID, NSString *sessionSecret, NSString *appVersion,
    NSString *timestamp, NSString *nonce, NSString *_Nullable cookie);

// The challenge solver: loads the gateway's own challenge page in a hidden WKWebView,
// lets the page pass Turnstile and verify itself, and answers with the grant the
// page's verify call returns. The sitekey lives on the page; no widget is rendered here.
// Cookies the page's browser session collected for the gateway ride in the exchange
// and later signed requests, never in the geeked path's cookie store.
void SGZarzChallengeGrant(NSString *challengeID, NSString *appVersion,
                          void (^done)(NSString *_Nullable grant, NSString *_Nullable error));
NSString *_Nullable SGZarzGatewayCookieHeader(void);

// A MultiSegment manifest, parsed the way the official extension reads Tidal MPDs:
// one initialization URL and the numbered media templates behind it.
@interface SGZarzManifestParts : NSObject
@property (nonatomic, copy) NSURL *initializationURL;
@property (nonatomic, copy) NSArray<NSURL *> *mediaURLs;
@property (nonatomic) NSInteger sampleRate;
@end

// The MPD reader's two steps, exposed for the harness's fixture tests.
NSString *_Nullable SGZarzMPDAttribute(NSString *mpd, NSString *attribute);
NSArray<NSNumber *> *SGZarzMPDSegmentRuns(NSString *mpd);

// Joins a parsed manifest's parts into one file at `destPath`, a few segments wide
// and without ever blocking a caller's queue. `done` once, with the file or the
// reason a segment failed. Exposed for the harness's assembly test.
void SGZarzAssemble(SGZarzManifestParts *parts, NSString *destPath,
                    void (^done)(NSURL *_Nullable file, NSString *_Nullable error));

// Percent-encodes everything outside the unreserved set — the strictness the
// gateway's query parameters and the challenge callback expect.
NSString *SGZarzURLEncode(NSString *text);

// Splits a Tidal manifest: a BTS manifest (JSON with a direct URL) answers with
// parts == nil and *directURL set; an MPD answers with parts filled. Both nil with
// *error when neither shape holds.
void SGZarzParseManifest(NSString *text, NSURL *_Nullable manifestURL,
                         SGZarzManifestParts *_Nullable *_Nullable parts,
                         NSURL *_Nullable *_Nullable directURL,
                         NSString *_Nullable *_Nullable codec,
                         NSString *_Nullable *_Nullable error);

NS_ASSUME_NONNULL_END
