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

// One playable answer from the server. url is a direct media or manifest address; encryption carries the
// server's own key when the item is CENC-sealed, which a later step unseals before playback. The module
// fills the fields and hands the object out.
@interface SGExternalStream : NSObject
@property (nonatomic) NSURL *url;
@property (nonatomic, copy) NSString *kind;      // audio | manifest
@property (nonatomic, copy) NSString *delivery;  // direct | dash | hls
@property (nonatomic, copy) NSString *quality;   // what the server returned
@property (nonatomic, copy) NSString *title;     // the server's resolved track
@property (nonatomic) NSInteger durationMs;
@property (nonatomic, nullable, copy) NSString *codec;
@property (nonatomic, nullable, copy) NSDictionary *encryption;
@end

// Asks the server for `title`/`artist` and calls `done` on the main queue with the first playable item
// of the quality ladder, or nil with *error when nothing playable came back. Network only; nothing plays.
void SGExternalFetchStream(NSString *title, NSString *artist, NSString *album, NSString *isrc,
                           NSInteger durationSeconds, void (^done)(SGExternalStream *_Nullable stream,
                                                                  NSString *_Nullable error));

UIViewController *SGExternalAudioSettingsPage(void);

NS_ASSUME_NONNULL_END
