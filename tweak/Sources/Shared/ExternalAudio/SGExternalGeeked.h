#import <Foundation/Foundation.h>
#import "ExternalAudio.h"

NS_ASSUME_NONNULL_BEGIN

// What the coordinator asks for: the playing song, as Spotify names it.
@interface SGExternalGeekedRequest : NSObject
@property (nonatomic, copy) NSString *title, *artist, *album, *isrc;
@property (nonatomic) NSInteger durationSeconds;
@property (nonatomic) NSInteger quality;   // SGExternalAudioQuality
@end

// Walks the match candidates and the quality ladder against the server and answers with the first
// playable item, or nil with *error when the ladder ran out. `done` on the main queue.
void SGExternalGeekedFetch(SGExternalGeekedRequest *request,
                           void (^done)(SGExternalStream *_Nullable stream, NSString *_Nullable error));

// The same match walk under one quality rung — the chain asks each source for one
// rung at a time, so a failed rung moves to the next source before the next rung.
void SGExternalGeekedFetchTier(SGExternalGeekedRequest *request, NSString *tier,
                               void (^done)(SGExternalStream *_Nullable stream, NSString *_Nullable error));

NS_ASSUME_NONNULL_END
