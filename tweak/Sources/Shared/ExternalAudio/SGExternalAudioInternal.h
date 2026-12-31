// Shared inside the module only: the settings readers every part agrees on, and the JWT's expiry.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

#define SGExternalAudioAPIToken @"amp_29b2lIr4mze4tK-P8QDOxfMZ9anCgJ9_uGTUks3nIyo"
#define SGExternalAudioDefaultServer @"https://music-api.geeked.wtf"
#define SGExternalAudioDefaultOrigin @"https://monochrome.st"
#define SGKeyExternalAudioLastStatus @"spotifyglass.externalAudio.lastStatus"
#define SGKeyExternalAudioCacheIndex @"spotifyglass.externalAudio.cacheIndex"

NSString *SGExternalAudioServerBase(void);   // the server, with a trailing slash removed
NSString *SGExternalAudioOrigin(void);       // the Origin header's value
NSString *SGExternalAudioUserAgent(void);    // the browser the requests speak as
void SGExternalAudioSetStatus(NSString *status);
// Whether the network in use is not the metered kind (the Wi-Fi-only and data-saver
// gates read it).
BOOL SGExternalNetworkAffordable(void);
// Bumped whenever a new fetch begins; in-flight ladder steps read it and abandon
// themselves when it has moved on, so superseded requests stop hitting the sources.
NSUInteger SGExternalAudioFetchEpoch(void);
NSString *SGExternalAudioStatus(void);
double SGExternalTurnstileJWTExpiry(NSString *jwt);  // exp from the payload, 0 when unreadable

// The same chain, leaving one source out for this request: a file that AVPlayer could not
// play is discarded and the song is asked for again from the other source first.
void SGExternalFetchStreamExcludingSource(NSString *title, NSString *artist, NSString *album,
                                           NSString *isrc, NSInteger durationSeconds,
                                           NSInteger quality, NSString *_Nullable skipSource,
                                           void (^done)(SGExternalStream *_Nullable stream,
                                                        NSString *_Nullable error));

// The same chain with a track key (the Spotify track URI): the last source and quality
// that played that track cleanly are tried first, and a source whose files failed
// playback is cooled down behind the other one.
void SGExternalFetchStreamForTrack(NSString *_Nullable trackKey, NSString *title,
                                    NSString *artist, NSString *album, NSString *isrc,
                                    NSInteger durationSeconds, NSInteger quality,
                                    NSString *_Nullable skipSource,
                                    void (^done)(SGExternalStream *_Nullable stream,
                                                 NSString *_Nullable error));
void SGExternalRememberRun(NSString *trackKey, NSString *source, NSString *quality);
void SGExternalChainClearRunMemory(void);
void SGExternalChainReportFailure(NSString *source);
void SGExternalChainReportSuccess(NSString *source);

NS_ASSUME_NONNULL_END
