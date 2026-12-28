// The coordinator: watches what plays, asks the server for the playing song, downloads it
// whole, and — once the download is ready — moves the sound over: an AVPlayer plays the
// file while Spotify's own output is muted, mirroring Spotify's position, pauses and
// seeks until the song changes. Anything that changes the sound (Sing, Lossless, a speed
// other than 1x) hands the sound back to Spotify instead.
#import "Core/SGCore.h"
#import "Shared/Player/PlayerState.h"
#import "Shared/Player/SpeedPitch.h"
#import "Shared/Lossless/SGLossless.h"
#import "Shared/Player/AudioQuality.h"
#import "Shared/Sing/Sing.h"
#import <AVFoundation/AVFoundation.h>
#import "ExternalAudio.h"
#import "SGExternalAudioInternal.h"
#import "SGExternalGeeked.h"
#import "SGExternalDecrypt.h"

// Geeked's quality names mapped onto the badge's tiers. Atmos has no tier of its own; the
// badge's top lossless tier stands in (the details name the source a local file).
static SGAudioTier SGExternalTierForQuality(NSString *quality) {
    if (quality.length == 0) return SGAudioTierNone;
    if ([quality hasPrefix:@"DOLBY_ATMOS"]) return SGAudioTierLossless24;
    if ([quality isEqualToString:@"HI_RES_LOSSLESS"]) return SGAudioTierLossless24;
    if ([quality isEqualToString:@"LOSSLESS"]) return SGAudioTierLossless;
    if ([quality isEqualToString:@"HIGH"]) return SGAudioTierVeryHigh;
    if ([quality isEqualToString:@"MEDIUM"]) return SGAudioTierNormal;
    if ([quality isEqualToString:@"LOW"]) return SGAudioTierLow;
    return SGAudioTierNone;
}

@interface SGExternalCoordinator : NSObject <SGPlayerStateObserver>
@end

@implementation SGExternalCoordinator {
    NSString *_uri;              // the song the current fetch/takeover belongs to
    BOOL _gaveUp;                // the server had nothing for _uri; wait for the next song
    AVPlayer *_player;
    NSURL *_takeoverFile;
    BOOL _takenOver;
    BOOL _fetching;              // a resolve-download chain is in flight
    double _fileDuration;        // the taken-over file's length; the handback line for short files
    id _endObserver;             // the item-end handback, removed at teardown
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
    _fetching = NO;
    _fileDuration = 0;
    SGAudioQualitySetExternalTier(SGAudioTierNone);
    if (_endObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_endObserver];
        _endObserver = nil;
    }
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

- (void)takeOver:(NSURL *)file tier:(SGAudioTier)tier {
    SPTPlayerState *state = SGPlayerState();
    BOOL paused = state.isPaused || !state.isPlaying;
    double position = state ? SGSingSourcePosition(state) : 0;
    if (position < 0) position = 0;
    _player = [AVPlayer playerWithURL:file];
    _player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
    _fileDuration = CMTimeGetSeconds(_player.currentItem.duration);
    [_player seekToTime:CMTimeMakeWithSeconds(MIN(position, MAX(_fileDuration - 0.3, 0)), 600)
        toleranceBefore:CMTimeMakeWithSeconds(0.05, 600)
        toleranceAfter:CMTimeMakeWithSeconds(0.2, 600)];
    // the file can be shorter than Spotify's song (the server's edit differs): at its end
    // the sound hands back to Spotify instead of falling silent
    _endObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
        object:_player.currentItem queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *note) {
            SGLog(@"external: the file ended; Spotify finishes the song");
            [self endTakeover];
        }];
    if (!paused) [_player play];
    _takenOver = YES;
    _takeoverFile = file;
    SGAudioQualitySetExternalTier(tier);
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
        if (state.isPlaying && !state.isPaused && !_fetching) [self fetchAndTakeOver:state attempt:0];
        return;
    }
    // the same song. A taken-over session survives buffering blips and transient
    // non-playing reports: only a real pause, the feature switch or a sound modifier
    // ends it (above and in the mirror below)
    if (_takenOver) {
        if (state.isPaused) {
            if (_player.rate != 0) [_player pause];
        } else if (_player.rate == 0) {
            [_player play];
        }
        return;
    }
    if (_fetching) return;
    if (_gaveUp) return;
    if (state.isPlaying && !state.isPaused && !_player) [self fetchAndTakeOver:state attempt:0];
}

- (void)playerStateDidReport:(SPTPlayerState *)state {
    if (!_takenOver || !_player) return;
    if (state.isPaused) {
        if (_player.rate != 0) [_player pause];
        return;
    }
    if (_player.rate == 0) {
        [_player play];
        return;
    }
    double target = SGSingSourcePosition(state);
    double current = CMTimeGetSeconds(_player.currentTime);
    // a handback when Spotify runs past the file's own end (the server's edit is shorter),
    // else a small drift becomes the rest of the song in silence
    if (_fileDuration > 0 && target > _fileDuration - 0.3) {
        SGLog(@"external: Spotify passed the file's end at %.1f s; Spotify finishes", target);
        [self endTakeover];
        return;
    }
    if (isfinite(target) && target >= 0 && fabs(target - current) > 0.5) {
        double clamped = MIN(target, MAX(_fileDuration - 0.3, 0));
        [_player seekToTime:CMTimeMakeWithSeconds(clamped, 600)
            toleranceBefore:CMTimeMakeWithSeconds(0.08, 600)
            toleranceAfter:CMTimeMakeWithSeconds(0.2, 600)];
    }
}

- (void)fetchAndTakeOver:(SPTPlayerState *)state attempt:(int)attempt {
    _fetching = YES;
    NSUInteger generation = ++_generation;
    NSString *title = state.track.trackTitle ?: @"";
    NSString *artist = state.track.artistName ?: @"";
    NSInteger duration = state.duration > 0 ? (NSInteger)state.duration : 0;
    SGLog(@"external: asking for %@ — %@", title, artist);
    SGExternalFetchStream(title, artist, @"", @"", duration,
        ^(SGExternalStream *stream, NSString *error) {
            if (self->_generation != generation) return;
            if (!stream) {
                self->_fetching = NO;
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
                    self->_fetching = NO;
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
            self->_fetching = NO;
            SGAudioTier tier = SGExternalTierForQuality(stream.quality);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_generation != generation) return;
                [self takeOver:playable tier:tier];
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
        __block BOOL lastEnabled = SGHidden(SGKeyExternalAudio);
        SGObservePrefs(^{
            dispatch_async(dispatch_get_main_queue(), ^{
                // Spotify writes defaults constantly; only the switch itself means anything
                BOOL enabled = SGHidden(SGKeyExternalAudio);
                if (enabled == lastEnabled) return;
                lastEnabled = enabled;
                [coordinator dropLastTrack];
                if (SGPlayerState()) [coordinator playerStateDidChange:SGPlayerState()];
            });
        });
    });
}
