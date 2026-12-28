// The coordinator: watches what plays, asks the server for the playing song, downloads it
// whole, and — once the download is ready — moves the sound over: an AVPlayer plays the
// file while Spotify's own output is muted, mirroring Spotify's position, pauses and
// seeks until the song changes. Anything that changes the sound (Sing, Lossless, a speed
// other than 1x) hands the sound back to Spotify instead.
#import "Core/SGCore.h"
#import "Shared/Player/PlayerState.h"
#import "Shared/Player/SpeedPitch.h"
#import "Shared/Lossless/SGLossless.h"
#import "Shared/Sing/Sing.h"
#import <AVFoundation/AVFoundation.h>
#import "ExternalAudio.h"
#import "SGExternalAudioInternal.h"
#import "SGExternalGeeked.h"
#import "SGExternalDecrypt.h"

@interface SGExternalCoordinator : NSObject <SGPlayerStateObserver>
@end

@implementation SGExternalCoordinator {
    NSString *_uri;              // the song the current fetch/takeover belongs to
    BOOL _gaveUp;                // the server had nothing for _uri; wait for the next song
    AVPlayer *_player;
    NSURL *_takeoverFile;
    BOOL _takenOver;
    NSUInteger _generation;      // bumped on every teardown; stale async work checks it
}

- (NSURL *)takeoverFileForURI:(NSString *)uri codec:(NSString *)codec {
    NSString *name = [uri componentsSeparatedByString:@":"].lastObject ?: @"track";
    NSString *ext = [codec isEqualToString:@"flac"] ? @"flac" : @"mp4";
    NSString *dir = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ExternalAudio"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
        attributes:nil error:nil];
    return [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:
        [NSString stringWithFormat:@"%@.%@", name, ext]]];
}

- (void)endTakeover {
    _generation++;
    _takenOver = NO;
    if (_player) { [_player pause]; _player = nil; }
    SGPlayerSetGain(1);
    if (_takeoverFile) {
        NSURL *file = _takeoverFile;
        _takeoverFile = nil;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
            [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        });
    }
}

- (void)dropLastTrack {
    _uri = nil;
    _gaveUp = NO;
    [self endTakeover];
}

- (void)takeOver:(NSURL *)file {
    SPTPlayerState *state = SGPlayerState();
    BOOL paused = state.isPaused || !state.isPlaying;
    double position = state ? SGSingSourcePosition(state) : 0;
    if (position < 0) position = 0;
    _player = [AVPlayer playerWithURL:file];
    _player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
    [_player seekToTime:CMTimeMakeWithSeconds(position, 600)
        toleranceBefore:CMTimeMakeWithSeconds(0.05, 600)
        toleranceAfter:CMTimeMakeWithSeconds(0.2, 600)];
    if (!paused) [_player play];
    _takenOver = YES;
    _takeoverFile = file;
    SGPlayerSetGain(0);
    SGLog(@"external: the sound moved over at %.1f s%s", position, paused ? " (paused)" : "");
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    NSString *uri = SGURIString(state.track.URI);
    BOOL enabled = SGHidden(SGKeyExternalAudio);
    BOOL soundModified = state.playbackSpeed != 1 || SGSingChangesSound()
        || SGFlag(SGKeyLossless, NO);
    if (!enabled || soundModified || !uri.length) {
        if (_takenOver) [self endTakeover];
        if (!enabled || !uri.length) [self dropLastTrack];
        return;
    }
    if (![uri isEqualToString:_uri]) {
        // a new song: whatever the old one held (player, files, in-flight work) goes
        [self endTakeover];
        _uri = uri;
        _gaveUp = NO;
        if (state.isPlaying && !state.isPaused) [self fetchAndTakeOver:state attempt:0];
        return;
    }
    // the same song: while taken over, only the pause/play mirror acts here; the
    // position mirror lives in playerStateDidReport
    if (_takenOver) {
        if (state.isPaused || !state.isPlaying) {
            if (_player.rate != 0) [_player pause];
        } else if (_player.rate == 0) {
            [_player play];
        }
        return;
    }
    // not taken over: a fetch may be in flight (it takes over when it lands); after a
    // give-up only a resume retries
    if (_gaveUp) return;
    if (state.isPlaying && !state.isPaused && !_player) [self fetchAndTakeOver:state attempt:0];
}

- (void)playerStateDidReport:(SPTPlayerState *)state {
    if (!_takenOver || !_player) return;
    if (state.isPaused || !state.isPlaying) {
        if (_player.rate != 0) [_player pause];
        return;
    }
    if (_player.rate == 0) [_player play];
    double target = SGSingSourcePosition(state);
    double current = CMTimeGetSeconds(_player.currentTime);
    if (isfinite(target) && target >= 0 && fabs(target - current) > 0.35) {
        [_player seekToTime:CMTimeMakeWithSeconds(target, 600)
            toleranceBefore:CMTimeMakeWithSeconds(0.08, 600)
            toleranceAfter:CMTimeMakeWithSeconds(0.2, 600)];
    }
}

- (void)fetchAndTakeOver:(SPTPlayerState *)state attempt:(int)attempt {
    NSUInteger generation = ++_generation;
    NSString *title = state.track.trackTitle ?: @"";
    NSString *artist = state.track.artistName ?: @"";
    NSInteger duration = state.duration > 0 ? (NSInteger)state.duration : 0;
    SGLog(@"external: asking for %@ — %@", title, artist);
    SGExternalFetchStream(title, artist, @"", @"", duration,
        ^(SGExternalStream *stream, NSString *error) {
            if (self->_generation != generation) return;
            if (!stream) {
                self->_gaveUp = YES;
                SGLog(@"external: nothing to play (%@)", error);
                return;
            }
            [self probeAndDownload:stream generation:generation attempt:attempt];
        });
}

- (void)probeAndDownload:(SGExternalStream *)stream
              generation:(NSUInteger)generation attempt:(int)attempt {
    NSMutableURLRequest *probe = [[NSMutableURLRequest alloc] initWithURL:stream.url
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
    [probe setValue:@"bytes=0-65535" forHTTPHeaderField:@"Range"];
    [[NSURLSession.sharedSession dataTaskWithRequest:probe
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
            NSInteger status = ((NSHTTPURLResponse *)response).statusCode ?: -1;
            if (self->_generation != generation) return;
            if (!(status == 200 || status == 206) || !data.length) {
                SGLog(@"external: the media answered %ld for %@", (long)status, stream.quality);
                if (attempt < 2) {
                    // the server hands out cached addresses that go stale; asking again
                    // often lands on a different source with a live one
                    [self fetchAndTakeOver:SGPlayerState() attempt:attempt + 1];
                } else {
                    self->_gaveUp = YES;
                    SGLog(@"external: giving up for this song");
                }
                return;
            }
            [self download:stream generation:generation];
        }] resume];
}

- (void)download:(SGExternalStream *)stream generation:(NSUInteger)generation {
    NSString *uri = _uri;
    NSURL *file = [self takeoverFileForURI:uri codec:stream.codec];
    [[NSURLSession.sharedSession downloadTaskWithURL:stream.url
        completionHandler:^(NSURL *location, NSURLResponse *response, NSError *err) {
            NSInteger status = ((NSHTTPURLResponse *)response).statusCode ?: -1;
            if (self->_generation != generation) return;
            if (!location || (status != 200 && status != 206)) {
                SGLog(@"external: the download failed (%ld)", (long)status);
                return;
            }
            NSError *error = nil;
            NSURL *playable = nil;
            if (stream.encryption) {
                NSString *keyHex = nil;
                NSDictionary *key = stream.encryption[@"key"];
                if ([key isKindOfClass:NSDictionary.class]) keyHex = key[@"value"];
                NSData *sealed = [NSData dataWithContentsOfURL:location];
                NSData *clear = sealed ? SGExternalDecryptCENC(sealed, keyHex, &error) : nil;
                if (!clear) {
                    SGLog(@"external: decrypt failed (%@)", error.localizedDescription ?: @"?");
                    return;
                }
                [clear writeToURL:file options:NSDataWritingAtomic error:&error];
                if (!error) playable = file;
            } else {
                if ([NSFileManager.defaultManager moveItemAtURL:location toURL:file error:&error])
                    playable = file;
            }
            if (!playable) {
                SGLog(@"external: the file did not come together (%@)",
                    error.localizedDescription ?: @"?");
                return;
            }
            NSDictionary *attrs = [NSFileManager.defaultManager
                attributesOfItemAtPath:playable.path error:nil];
            SGLog(@"external: ready — %@ %@ (%lu bytes)", stream.quality, stream.codec,
                (unsigned long)[attrs[NSFileSize] unsignedLongValue]);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_generation != generation) return;
                [self takeOver:playable];
            });
        }] resume];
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
