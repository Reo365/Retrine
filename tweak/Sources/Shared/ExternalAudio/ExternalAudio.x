// The coordinator: watches what plays, asks the server for the playing song, downloads it
// whole, and — once the download is ready — moves the sound over: an AVPlayer plays the
// file while Spotify's own output is muted, mirroring Spotify's position, pauses and
// seeks until the song changes. The handovers fade, the way Spotify's own play and pause
// do. Anything that changes the sound (Sing, Lossless, a speed other than 1x) hands the
// sound back to Spotify instead.
#import "Core/SGCore.h"
#import "Shared/Player/PlayerState.h"
#import "Shared/Player/SpeedPitch.h"
#import "Shared/Player/AudioQuality.h"
#import "Shared/Sing/Sing.h"
#import "Shared/Lossless/SGLossless.h"
#import <AVFoundation/AVFoundation.h>
#import "ExternalAudio.h"
#import "SGExternalAudioInternal.h"
#import "SGExternalGeeked.h"
#import "SGExternalDecrypt.h"

// Geeked's quality names mapped onto the badge's tiers. Atmos has a tier of its own now,
// drawn like Apple Music's: the spatial-audio glyph and the English name in every language.
static SGAudioTier SGExternalTierForQuality(NSString *quality) {
    if (quality.length == 0) return SGAudioTierNone;
    if ([quality hasPrefix:@"DOLBY_ATMOS"]) return SGAudioTierDolbyAtmos;
    if ([quality isEqualToString:@"HI_RES_LOSSLESS"]) return SGAudioTierLossless24;
    if ([quality isEqualToString:@"LOSSLESS"]) return SGAudioTierLossless;
    if ([quality isEqualToString:@"HIGH"]) return SGAudioTierVeryHigh;
    if ([quality isEqualToString:@"MEDIUM"]) return SGAudioTierNormal;
    if ([quality isEqualToString:@"LOW"]) return SGAudioTierLow;
    return SGAudioTierNone;
}

@interface SGExternalCoordinator : NSObject <SGPlayerStateObserver>
- (void)seekCommand;
@end

@implementation SGExternalCoordinator {
    NSString *_uri;              // the song the current fetch/takeover belongs to
    BOOL _gaveUp;                // the server had nothing for _uri; wait for the next song
    AVPlayer *_player;
    NSURL *_takeoverFile;
    BOOL _takenOver;
    BOOL _fetching;              // a resolve-download chain is in flight
    double _fileDuration;        // the taken-over file's length; the handback line for short files
    BOOL _pendingPlay;           // the song was playing when the takeover began
    BOOL _pendingSeek;           // the takeover's seek lands once the item is ready
    BOOL _forceSync;             // a seek command arrived; the next report moves the file at once
    BOOL _statusObserved;
    NSTimer *_fadeTimer;
    void (^_fadeDone)(void);
    id _endObserver;             // the item-end handback, removed at teardown
    NSUInteger _generation;      // bumped on every teardown; stale async work checks it
}

static void *kItemStatusContext = &kItemStatusContext;

// The position Spotify's player is at right now: its reports stamp a position and it runs
// on from there at the playback speed (SPTPlayer.h), so the property is already live.
- (double)mirrorTarget {
    SPTPlayerState *state = SGPlayerState();
    if (!state) return NAN;
    return SGSingSourcePosition(state);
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

- (void)dropLastTrack {
    _uri = nil;
    _gaveUp = NO;
    [self endTakeover];
}

// The file's volume glides between levels over a tenth of a second, the way Spotify's own
// play and pause soften their edges. The completion runs whatever had to wait for the
// glide (a pause, a file's removal).
- (void)fadePlayer:(AVPlayer *)player to:(float)target done:(void (^)(void))done {
    [_fadeTimer invalidate];
    _fadeTimer = nil;
    void (^previous)(void) = _fadeDone;
    _fadeDone = nil;
    if (previous) previous();
    if (!player) {
        if (done) done();
        return;
    }
    float from = player.volume;
    if (fabsf(target - from) < 0.02f) {
        player.volume = target;
        if (done) done();
        return;
    }
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    _fadeDone = done;
    _fadeTimer = [NSTimer timerWithTimeInterval:1.0 / 60.0 repeats:YES block:^(NSTimer *timer) {
        double t = (CFAbsoluteTimeGetCurrent() - start) / 0.15;
        if (t >= 1 || !player) {
            player.volume = target;
            [timer invalidate];
            if (timer == self->_fadeTimer) self->_fadeTimer = nil;
            void (^completion)(void) = self->_fadeDone;
            self->_fadeDone = nil;
            if (completion) completion();
            return;
        }
        player.volume = from + (target - from) * (float)t;
    }];
    [NSRunLoop.mainRunLoop addTimer:_fadeTimer forMode:NSRunLoopCommonModes];
}

- (void)endTakeover {
    _generation++;
    _takenOver = NO;
    _fetching = NO;
    _pendingPlay = NO;
    _pendingSeek = NO;
    _forceSync = NO;
    _fileDuration = 0;
    SGAudioQualitySetExternalTier(SGAudioTierNone);
    if (_endObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_endObserver];
        _endObserver = nil;
    }
    AVPlayer *player = _player;
    _player = nil;
    NSURL *file = _takeoverFile;
    _takeoverFile = nil;
    SGPlayerSetGain(1);  // Spotify's sound rises while the file's falls: one crossfade
    if (player) {
        if (_statusObserved) {
            [player.currentItem removeObserver:self forKeyPath:@"status"
                                       context:kItemStatusContext];
            _statusObserved = NO;
        }
        void (^cleanup)(void) = ^{
            if (file) [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        };
        if (player.rate != 0) {
            [self fadePlayer:player to:0 done:^{ [player pause]; cleanup(); }];
        } else {
            [player pause];
            cleanup();
        }
    }
}

- (void)takeOver:(NSURL *)file tier:(SGAudioTier)tier {
    SPTPlayerState *state = SGPlayerState();
    BOOL paused = state.isPaused || !state.isPlaying;
    double position = state ? SGSingSourcePosition(state) : 0;
    if (position < 0) position = 0;
    _player = [AVPlayer playerWithURL:file];
    _player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
    _fileDuration = CMTimeGetSeconds(_player.currentItem.duration);  // NaN until the item loads
    // A seek on an item that is not ready yet is dropped, which played songs from the
    // beginning: the player waits paused for the item to become ready, seeks then, and
    // only then starts (or stays paused, for a paused song).
    _pendingPlay = !paused;
    _pendingSeek = YES;
    _player.volume = 0;
    [_player.currentItem addObserver:self forKeyPath:@"status"
                             options:NSKeyValueObservingOptionNew
                             context:kItemStatusContext];
    _statusObserved = YES;
    _endObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
        object:_player.currentItem queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *note) {
            SGLog(@"external: the file ended; Spotify finishes the song");
            [self endTakeover];
        }];
    _takenOver = YES;
    _takeoverFile = file;
    SGAudioQualitySetExternalTier(tier);
    SGPlayerSetGain(0);
    SGLog(@"external: the sound moved over at %.1f s%s", position, paused ? " (paused)" : "");
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if (context != kItemStatusContext) return;
    if (!_player || object != _player.currentItem) return;
    if (_player.currentItem.status != AVPlayerItemStatusReadyToPlay || !_pendingSeek) return;
    _pendingSeek = NO;
    // at creation the duration is still NaN; only now does the item know its length
    _fileDuration = CMTimeGetSeconds(_player.currentItem.duration);
    if (!isfinite(_fileDuration) || _fileDuration <= 0) _fileDuration = 0;
    double target = MIN(MAX([self mirrorTarget], 0), MAX(_fileDuration - 0.3, 0));
    [_player seekToTime:CMTimeMakeWithSeconds(target, 600)
        toleranceBefore:kCMTimeZero toleranceAfter:CMTimeMakeWithSeconds(0.2, 600)];
    if (_pendingPlay) {
        [_player play];
        [self fadePlayer:_player to:1 done:nil];
    } else {
        _player.volume = 1;  // a paused takeover waits at full volume for the mirror
    }
}

- (void)seekCommand {
    if (!_takenOver) return;
    _forceSync = YES;
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    NSString *uri = SGURIString(state.track.URI);
    BOOL enabled = SGHidden(SGKeyExternalAudio);
    BOOL soundModified = state.playbackSpeed != 1 || SGSingChangesSound()
        || SGFlag(SGKeyLossless, NO);
    if (!enabled || soundModified || !uri.length) {
        // an empty uri here is a transient report, not a song change: keep the session
        if (_takenOver && uri.length) [self endTakeover];
        if (!enabled || soundModified) [self dropLastTrack];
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
            if (_player.rate != 0) [self fadePlayer:_player to:0 done:^{ [_player pause]; }];
        } else if (_player.rate == 0) {
            [_player play];
            [self fadePlayer:_player to:1 done:nil];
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
        if (_player.rate != 0) [self fadePlayer:_player to:0 done:^{ [_player pause]; }];
        return;
    }
    if (_player.rate == 0) {
        [_player play];
        [self fadePlayer:_player to:1 done:nil];
        return;
    }
    if (_fadeTimer) return;  // a glide is running; the next report re-checks
    double target = SGSingSourcePosition(state);
    double current = CMTimeGetSeconds(_player.currentTime);
    if (!isfinite(_fileDuration) || _fileDuration <= 0)
        _fileDuration = CMTimeGetSeconds(_player.currentItem.duration);
    // a handback when Spotify runs past the file's own end (the server's edit is shorter),
    // else a small drift becomes the rest of the song in silence. A seek command (the
    // lyrics' lines, the scrubber) moves the file at once instead of drifting there.
    if (_fileDuration > 0 && target > _fileDuration - 0.3) {
        SGLog(@"external: Spotify passed the file's end at %.1f s; Spotify finishes", target);
        [self endTakeover];
        return;
    }
    if (_forceSync || fabs(target - current) > 0.5) {
        _forceSync = NO;
        double clamped = MIN(MAX(target, 0), MAX(_fileDuration - 0.3, 0));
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
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_generation != generation) return;
                _fetching = NO;
                [self takeOver:playable tier:SGExternalTierForQuality(stream.quality)];
            });
        }] resume];
}

@end

// The lyrics' line taps and the scrubber's lands seek Spotify's player through this
// controller; a seek while the takeover holds moves the file at once (the next report
// would take a moment, and the drift it leaves is heard).
static SGExternalCoordinator *sg_coordinator;

%hook SPTEsperantoPlayer
- (id)seekTo:(double)position relative:(long long)relative options:(id)options
   creatorTimestampPositionMs:(double)creator {
    [sg_coordinator seekCommand];
    return %orig;
}
%end

%ctor {
    %init;
    dispatch_async(dispatch_get_main_queue(), ^{
        sg_coordinator = [SGExternalCoordinator new];
        SGAddPlayerStateObserver(sg_coordinator);
        if (SGPlayerState()) [sg_coordinator playerStateDidChange:SGPlayerState()];
        __block BOOL lastEnabled = SGHidden(SGKeyExternalAudio);
        SGObservePrefs(^{
            dispatch_async(dispatch_get_main_queue(), ^{
                // Spotify writes defaults constantly; only the switch itself means anything
                BOOL enabled = SGHidden(SGKeyExternalAudio);
                if (enabled == lastEnabled) return;
                lastEnabled = enabled;
                [sg_coordinator dropLastTrack];
                if (SGPlayerState()) [sg_coordinator playerStateDidChange:SGPlayerState()];
            });
        });
    });
}
