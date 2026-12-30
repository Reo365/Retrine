// ExternalAudio: the playing song's sound comes from a Geeked server (music-api.geeked.wtf) instead of
// Spotify's own stream. While a song plays, the mod asks the server for the same song by title, artist
// and ISRC and downloads it; playback moves to it once it is ready and Spotify's own audio is muted
// until the song changes or the listener seeks.
//
//     ExternalAudio.x        the coordinator: what plays now, when to fetch, what to throw away
//     ExternalAudioSettings.m  the page under Audio & playback
//     SGExternalGeeked.m     the server client: candidates, quality ladder, the V2 response
//     SGExternalTurnstile.m  the Cloudflare Turnstile JWT the server asks for
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

#define SGKeyExternalAudio @"spotifyglass.externalAudio"                 // off until switched on
#define SGKeyExternalAudioServer @"spotifyglass.externalAudio.server"    // blank: music-api.geeked.wtf
#define SGKeyExternalAudioOrigin @"spotifyglass.externalAudio.origin"    // blank: monochrome.st
#define SGKeyExternalAudioQuality @"spotifyglass.externalAudio.quality"  // 0 Atmos first, 1 Hi-Res, 2 Lossless

NS_ASSUME_NONNULL_BEGIN

// The external server's qualities, as the preference stores them and the chip menu
// names them. High is the 320 kbps tier for AirPods-style listening; its ladder leads
// with the low-bitrate Atmos variant (EAC3_HIGH) instead of full Dolby Atmos.
typedef NS_ENUM(NSInteger, SGExternalAudioQuality) {
    SGExternalAudioQualityNone = -1,
    SGExternalAudioQualityDolbyAtmos = 0,
    SGExternalAudioQualityHiResLossless = 1,
    SGExternalAudioQualityLossless = 2,
    SGExternalAudioQualityHigh = 3,
};

// One playable answer from the server. url is a direct media or manifest address; encryption carries the
// server's own key when the item is CENC-sealed, which a later step unseals before playback. The module
// fills the fields and hands the object out.
@interface SGExternalStream : NSObject
@property (nonatomic) NSURL *url;
@property (nonatomic, copy) NSString *kind;      // audio | manifest
@property (nonatomic, copy) NSString *delivery;  // direct | dash | hls
@property (nonatomic, copy) NSString *quality;   // what the server returned
@property (nonatomic, copy, nullable) NSString *source;  // geeked | zarz (set by the chain)
@property (nonatomic, copy) NSString *title;     // the server's resolved track
@property (nonatomic) NSInteger durationMs;
@property (nonatomic, nullable, copy) NSString *codec;
@property (nonatomic, nullable, copy) NSDictionary *encryption;
@end

// Asks the server for `title`/`artist` and calls `done` on the main queue with the first playable item
// of the quality ladder for `quality` (never a lossy tier below Spotify's), or nil with *error when
// nothing playable came back. Network only; nothing plays.
void SGExternalFetchStream(NSString *title, NSString *artist, NSString *album, NSString *isrc,
                           NSInteger durationSeconds, NSInteger quality,
                           void (^done)(SGExternalStream *_Nullable stream,
                                        NSString *_Nullable error));

// Whether the playing song's sound is held by the external source (including the short handover
// between two external files). Main thread.
BOOL SGExternalAudioPlaying(void);
// The quality of the external file that is playing, one of the SGExternalAudioQuality cases, or
// SGExternalAudioQualityNone while no external file with a known quality plays. Main thread.
NSInteger SGExternalAudioPlayingQuality(void);
// The stored quality preference (one of the SGExternalAudioQuality cases), read on any thread.
NSInteger SGExternalAudioPreferredQuality(void);
// Stores `quality` and switches the current song's external source to it at once when external
// audio is playing. Main thread.
void SGExternalAudioSelectQuality(NSInteger quality);

// Drops every cached song except the one playing. Main thread.
void SGExternalAudioClearCache(void);

UIViewController *SGExternalAudioSettingsPage(void);

NS_ASSUME_NONNULL_END
