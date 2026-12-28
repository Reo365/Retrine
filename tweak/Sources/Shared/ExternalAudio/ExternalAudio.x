// The coordinator: watches what plays, and while the feature is on asks the server for the playing song
// once per track and proves the answer by reading the head of it. The handover to Spotify's audio is the
// next step; this runs read-only, so a failed fetch changes nothing.
#import "Core/SGCore.h"
#import "Shared/Player/PlayerState.h"
#import "ExternalAudio.h"

@interface SGExternalCoordinator : NSObject <SGPlayerStateObserver>
@end

@implementation SGExternalCoordinator {
    NSString *_uri;
    NSURLSessionDataTask *_probe;
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    NSString *uri = SGURIString(state.track.URI);
    if (!SGHidden(SGKeyExternalAudio) || !state.isPlaying || state.isPaused || !uri.length) {
        [_probe cancel];
        _probe = nil;
        return;
    }
    if ([uri isEqualToString:_uri]) return;
    _uri = uri;
    NSString *title = state.track.trackTitle ?: @"";
    NSString *artist = state.track.artistName ?: @"";
    SGLog(@"external: asking for %@ — %@", title, artist);
    // The ISRC lookup is the next step; the server matches well enough by name for the probe.
    __weak typeof(self) weakSelf = self;
    SGExternalFetchStream(title, artist, @"", @"", state.duration > 0 ? (NSInteger)state.duration : 0,
        ^(SGExternalStream *stream, NSString *error) {
            if (!stream) {
                SGLog(@"external: nothing to play (%@)", error);
                return;
            }
            SGLog(@"external: %@ %@ via %@ (%@%@, the server says %@)", stream.quality, stream.delivery,
                stream.kind, stream.codec ?: @"?", stream.encryption ? @", sealed" : @"", stream.title);
            // Prove the address serves audio: read its head, then let it go.
            SGExternalCoordinator *strongSelf = weakSelf;
            if (!strongSelf) return;
            NSMutableURLRequest *probe = [[NSMutableURLRequest alloc] initWithURL:stream.url
                cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:25];
            [probe setValue:@"bytes=0-262143" forHTTPHeaderField:@"Range"];
            strongSelf->_probe = [NSURLSession.sharedSession dataTaskWithRequest:probe
                completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
                    NSInteger status = ((NSHTTPURLResponse *)response).statusCode ?: -1;
                    NSString *mime = response.MIMEType ?: @"?";
                    SGLog(@"external: the media answered %ld, %@, %lu bytes", (long)status, mime,
                        (unsigned long)(data.length ?: 0));
                }];
            [strongSelf->_probe resume];
        });
}

- (void)dropLastTrack {
    _uri = nil;
}

@end

%ctor {
    %init;
    dispatch_async(dispatch_get_main_queue(), ^{
        static SGExternalCoordinator *coordinator;
        coordinator = [SGExternalCoordinator new];
        SGAddPlayerStateObserver(coordinator);
        if (SGPlayerState()) [coordinator playerStateDidChange:SGPlayerState()];
        // The switch applies at once: a fresh on re-asks for the song that already plays.
        SGObservePrefs(^{
            dispatch_async(dispatch_get_main_queue(), ^{
                [coordinator dropLastTrack];
                if (SGPlayerState()) [coordinator playerStateDidChange:SGPlayerState()];
            });
        });
    });
}
