// The zarz community gateway client: it answers one quality-ladder rung for the
// playing song — Tidal FLAC, Tidal Dolby Atmos (assembled from the manifest's
// segments into one file) or Qobuz FLAC — racing its two providers for the rung.
// Authentication, signing and the challenge flow live in SGExternalZarzSession and
// SGExternalZarzChallenge; nothing here touches the geeked path's state.
#import <Foundation/Foundation.h>
#import "ExternalAudio.h"

NS_ASSUME_NONNULL_BEGIN

// What the coordinator asks for: the playing song, as Spotify names it.
@interface SGExternalZarzRequest : NSObject
@property (nonatomic, copy) NSString *title, *artist, *album, *isrc;
@property (nonatomic) NSInteger durationSeconds;
@property (nonatomic) NSInteger quality;   // SGExternalAudioQuality
@end

// One rung of the quality ladder ("DOLBY_ATMOS", "HI_RES_LOSSLESS", "LOSSLESS"),
// asked of Tidal and Qobuz at once with the first playable answer winning. `done`
// on the main queue with the stream, or nil with *error when the rung ran dry.
void SGExternalZarzFetchTier(SGExternalZarzRequest *request, NSString *tier,
                             void (^done)(SGExternalStream *_Nullable stream,
                                          NSString *_Nullable error));

NS_ASSUME_NONNULL_END
