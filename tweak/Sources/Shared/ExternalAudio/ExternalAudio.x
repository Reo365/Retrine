// The coordinator: watches what plays, asks the server for the playing song, downloads it
// whole, and — once the download is ready — moves the sound over: an AVPlayer plays the
// file while Spotify's own output is muted, mirroring Spotify's position, pauses and
// seeks until the song changes. The handover lines the playing file up with Spotify's
// clock while silent, then crossfades the two aligned copies; handing back crossfades the
// other way. When the file decodes to stereo PCM, it instead replaces Spotify's source
// inside Spotify's own render chain, so Sing, speed and pitch, effects, haptics and the
// visualizer see it as Spotify's sound. Multichannel or unreadable files and Lossless keep
// the muted-Spotify AVPlayer fallback, where Sing/speed hand the sound back to Spotify.
#import "Core/SGCore.h"
#import "Shared/Player/PlayerState.h"
#import "Shared/Player/SpeedPitch.h"
#import "Shared/Player/AudioQuality.h"
#import "Shared/Sing/Sing.h"
#import "Shared/Lossless/SGLossless.h"
#import "SGExternalPCM.h"
#import <AVFoundation/AVFoundation.h>
#import "ExternalAudio.h"
#import "SGExternalAudioInternal.h"
#import "SGExternalGeeked.h"
#import "SGExternalZarzInternal.h"
#import "SGExternalDecrypt.h"
#import "Core/SGDataRoot.h"
#import <Network/Network.h>

// Geeked's quality names mapped onto the badge's tiers. Atmos has a tier of its own now,
// drawn like Apple Music's: the spatial-audio glyph and the English name in every language.
static SGAudioTier SGExternalTierForQuality(NSString *quality) {
    if (quality.length == 0) return SGAudioTierNone;
    if ([quality hasPrefix:@"DOLBY_ATMOS"]) return SGAudioTierDolbyAtmos;
    if ([quality isEqualToString:@"HI_RES_LOSSLESS"]) return SGAudioTierLossless24;
    if ([quality isEqualToString:@"LOSSLESS"]) return SGAudioTierLossless;
    if ([quality isEqualToString:@"HIGH"] || [quality isEqualToString:@"320"])
        return SGAudioTierVeryHigh;
    if ([quality isEqualToString:@"MEDIUM"]) return SGAudioTierNormal;
    if ([quality isEqualToString:@"LOW"]) return SGAudioTierLow;
    return SGAudioTierNone;
}

// The cache outlives the process: one folder under the data root, an index in the
// defaults, and an LRU bound in bytes. A replayed song (and a prefetched next track)
// skips the lookup and the download even after a relaunch.
static const NSUInteger kSGCacheByteCap = (NSUInteger)1536 * 1024 * 1024;
// The native FLAC wrapper's STREAMINFO/seek table was rebuilt with fixed header offsets
// before the UTF-8 frame-number shift was honoured. Cached FLAC files from that build
// carry a wrong length and seek table; they are dropped once rather than replayed.
static const NSInteger kSGExternalFlacCacheVersion = 2;
// Whether the network is not the metered kind, kept current by the path monitor.
static BOOL sgExternalNotExpensive = YES;
// Whether the network asks to be treated as constrained (Low Data Mode / hotspot).
static BOOL sgExternalConstrained = NO;
// After a manual clear the prefetch holds off for a while, so the emptied state is
// not undone behind the listener's back the moment the next song starts.
static NSDate *sgCacheClearGrace;
// A song that came up empty is not asked for again for a while — a replay, a scrub to
// the start or a repeat-one must not send the whole ladder out for a known nothing.
static const NSTimeInterval kSGEmptyTrackTTL = 10 * 60;

BOOL SGExternalNetworkAffordable(void) {
    return sgExternalNotExpensive;
}

static NSUInteger sgFetchEpoch;
NSUInteger SGExternalAudioFetchEpoch(void) {
    return sgFetchEpoch;
}
static NSUInteger SGExternalAudioFetchEpochBump(void) {
    return ++sgFetchEpoch;
}
// Position tolerance while the external file mirrors Spotify. Wider than a frame, narrow enough
// that the takeover never sits audibly behind the scrubber.
// The file runs at its native rate: rate trims and frequent seeks both color or interrupt the
// sound. Handoffs start aligned, pause/resume realigns while the output is silent, and the
// mirror only seeks on an explicit seek or a large persistent offset.
static const double kSGSyncSeekThreshold = 0.5;
static const double kSGSyncReadyTolerance = 0.015;
// Handover crossfades the two aligned copies of the song; shorter glides close the outgoing
// file on a track change. Pause/resume glide as briefly as Spotify's own transport — a 20 ms
// ramp that only keeps the switch click-free.
static const NSTimeInterval kSGHandoffCrossfade = 0.20;
static const NSTimeInterval kSGHandoffFade = 0.02;
static const NSTimeInterval kSGHandoffQuickFade = 0.06;
static const NSTimeInterval kSGPauseFade = 0.02;
// The external file runs a little ahead of Spotify's reported position: AVPlayer's output
// pipeline carries the sound a bit longer than Spotify's own, so aligning the read-heads would
// still land the external copy behind what is heard. Every target — paused resume, the
// handover and the mirror — uses this same lead, so a seek never changes the offset. One value
// for every format: the downloaded file plays through the same AVPlayer pipeline either way.
static const double kSGPlayLead = 0.05;
// A native FLAC file does not play through that pipeline the same way: its decode path
// holds decoded audio the item's clock reads behind, so the sound runs ahead of the
// clock (and of Spotify's position) by a few hundred milliseconds — every FLAC, from
// either source, while the MP4 containers (EC-3 Atmos, assembled fMP4) line up with the
// plain lead. The FLAC lead therefore starts below zero, putting the clock behind
// Spotify's position by the skew, and the listener's sync offset rides on top of both.
static const double kSGFlacPipelineSkew = 0.4;
// A forced realignment moves the file for any drift a listener could ask about — a scrub, or
// a sync-offset change — so even a few milliseconds get corrected.
static const double kSGSyncForcedTolerance = 0.004;
// Handover lines the silent, rolling file up to the lead by seeking while muted, adding the
// measured seek stall to each target so retries converge, then crossfades at native rate.
static const double kSGHandoffTolerance = 0.012;
static const int kSGHandoffAligns = 8;
static const double kSGSeekLeadGuess = 0.02;

// What the bytes actually are: fLaC with a sane STREAMINFO, an MP4 family box, or a
// lossy (AAC ADTS / MPEG audio / ID3-tagged) stream. nil means nothing playable — a
// truncated download, an error page or an unreadable container, which AVPlayer would
// otherwise reject with a generic item failure after the handoff has begun.
static NSString *SGExternalContentKind(NSURL *file) {
    if (!file.isFileURL) return nil;
    NSData *head = [NSData dataWithContentsOfURL:file options:NSDataReadingMappedIfSafe
        error:nil];
    if (head.length < 12) return nil;
    const uint8_t *b = head.bytes;
    if (head.length >= 42 && memcmp(b, "fLaC", 4) == 0) {
        uint32_t rate = ((uint32_t)b[18] << 12) | ((uint32_t)b[19] << 4) | (b[20] >> 4);
        uint32_t channels = ((b[20] >> 1) & 7) + 1;
        uint32_t bits = (((b[20] & 1) << 4) | (b[21] >> 4)) + 1;
        return (rate > 0 && channels > 0 && bits > 0) ? @"flac" : nil;
    }
    if (memcmp(b + 4, "ftyp", 4) == 0 || memcmp(b + 4, "styp", 4) == 0
        || memcmp(b + 4, "moov", 4) == 0 || memcmp(b + 4, "moof", 4) == 0
        || memcmp(b + 4, "sidx", 4) == 0 || memcmp(b + 4, "free", 4) == 0) return @"mp4";
    if (b[0] == 0xFF && (b[1] & 0xF6) == 0xF0) return @"aac";   // ADTS
    if (memcmp(b, "ID3", 3) == 0
        || (b[0] == 0xFF && (b[1] & 0xE0) == 0xE0 && (b[1] & 0x06) != 0)) return @"mp3";
    return nil;
}

static BOOL SGExternalFilePlayable(NSURL *file) {
    return SGExternalContentKind(file) != nil;
}

// A payload that landed under the wrong name is renamed by content, so AVPlayer picks
// the right demuxer and the cache stops misleading the next launch.
static NSURL *SGExternalRenamedForContent(NSURL *playable) {
    if (!playable) return nil;
    NSString *kind = SGExternalContentKind(playable);
    if (!kind.length) return playable;
    if ([playable.path.pathExtension.lowercaseString isEqualToString:kind]) return playable;
    NSURL *renamed = [playable.URLByDeletingPathExtension
        URLByAppendingPathExtension:kind];
    [NSFileManager.defaultManager removeItemAtURL:renamed error:nil];
    if ([NSFileManager.defaultManager moveItemAtURL:playable toURL:renamed error:nil])
        return renamed;
    return playable;
}

static NSURL *SGExternalFlacRenamed(NSURL *playable) {
    return SGExternalRenamedForContent(playable);
}

// The server's muxed FLAC — FLAC frames inside a fragmented MP4 whose timing AVPlayer
// reads wrong — rebuilt in place as a native FLAC stream. An already-plain FLAC passes
// through; a container without a FLAC entry fails here and plays as it came.
static NSURL *SGExternalFlacNormalized(SGExternalStream *stream, NSURL *playable) {
    if (!playable || !stream.codec.length
        || [stream.codec caseInsensitiveCompare:@"flac"] != NSOrderedSame) return playable;
    NSData *payload = [NSData dataWithContentsOfURL:playable options:0 error:nil];
    if (payload.length <= 8
        || (payload.length >= 4 && memcmp(payload.bytes, "fLaC", 4) == 0)) return playable;
    double reference = stream.durationMs > 0 ? stream.durationMs / 1000.0 : 0;
    SPTPlayerState *live = SGPlayerState();
    if (live && live.duration > 0) reference = live.duration;
    NSError *unwrapError = nil;
    NSData *clear = SGExternalDecryptCENC(payload, @"00000000000000000000000000000000",
        reference, &unwrapError);
    if (clear.length >= 4 && memcmp(clear.bytes, "fLaC", 4) == 0) {
        if ([clear writeToFile:playable.path options:NSDataWritingAtomic error:nil])
            SGLog(@"external: the muxed FLAC came out as a native stream (%lu bytes)",
                (unsigned long)clear.length);
        else
            SGLog(@"external: the native FLAC did not write");
        return playable;
    }
    SGLog(@"external: the FLAC container stayed as downloaded (%@)",
        unwrapError.localizedDescription ?: @"no FLAC entry");
    return playable;
}

static NSInteger SGExternalMenuQualityForTier(SGAudioTier tier) {
    switch (tier) {
        case SGAudioTierDolbyAtmos: return SGExternalAudioQualityDolbyAtmos;
        case SGAudioTierLossless24: return SGExternalAudioQualityHiResLossless;
        case SGAudioTierLossless: return SGExternalAudioQualityLossless;
        case SGAudioTierVeryHigh: return SGExternalAudioQualityHigh;
        default: return SGExternalAudioQualityNone;
    }
}

@interface SGExternalCoordinator : NSObject <SGPlayerStateObserver>
- (void)seekCommand;
- (void)stopPCMSource;
- (void)ensurePCMSource;
- (void)startPCMHandoffToPlayer:(AVPlayer *)player;
- (double)pcmTargetForPosition:(double)position;
- (void)seekPCMToTrackPosition:(double)position;
- (void)pcmSourceFailed:(NSString *)reason;
- (void)observePCMPosition:(double)position state:(SPTPlayerState *)state;
- (void)reportActivePlaybackSuccess;
- (BOOL)isPlayingExternally;
- (NSInteger)playingQuality;
- (void)selectQuality:(NSInteger)quality;
- (void)persistCacheIndex;
- (void)removeCacheEntryForKey:(NSString *)key deleteFile:(BOOL)deleteFile;
- (NSString *)cachedKeyForURI:(NSString *)uri;
- (void)schedulePrefetch;
- (void)handOverFromPrefetch:(NSString *)nextUri;
- (void)fetchChain:(NSString *)title artist:(NSString *)artist album:(NSString *)album
              isrc:(NSString *)isrc duration:(NSInteger)duration quality:(NSInteger)quality
        generation:(NSUInteger)generation;
- (void)clearCache;
- (void)retryAfterNetworkChange;
- (void)stopForRemotePlayback;
@end

@interface SPTEsperantoCosmosTransport : NSObject
- (id)callSingle:(NSString *)service method:(NSString *)method payload:(NSData *)payload
      onResponse:(void (^)(NSData *answer))done;
@end


// --- The track's own metadata: ISRC and the original names, read from Spotify's
// metadata service through the cosmos transport Spotify's own calls ride on. One
// GetEntity call per track answers a MetadataItem whose track carries the external
// ids (the ISRC among them), the name and the duration.

static id sgCosmosTransport;   // Spotify's cosmos transport, captured from its own calls

static BOOL SGProtoNext(const uint8_t *b, NSUInteger len, NSUInteger *pos,
                        NSUInteger *fieldOut, int *wireOut,
                        const uint8_t **payloadOut, NSUInteger *payloadLenOut,
                        NSInteger *varOut) {
    NSUInteger p = *pos;
    while (p < len) {
        uint64_t tag = 0; int shift = 0;
        while (p < len) {
            uint8_t c = b[p]; tag |= (uint64_t)(c & 0x7f) << shift; p += 1;
            if (!(c & 0x80)) break;
            shift += 7;
        }
        if (shift > 63) return NO;
        NSUInteger field = (NSUInteger)(tag >> 3);
        int wire = (int)(tag & 7);
        if (field == 0) return NO;
        if (wire == 2) {
            uint64_t ln = 0; shift = 0;
            while (p < len) {
                uint8_t c = b[p]; ln |= (uint64_t)(c & 0x7f) << shift; p += 1;
                if (!(c & 0x80)) break;
                shift += 7;
            }
            if (p + ln > len) return NO;
            *fieldOut = field; *wireOut = 2; *payloadOut = b + p;
            *payloadLenOut = (NSUInteger)ln; *pos = p + (NSUInteger)ln;
            if (varOut) *varOut = -1;
            return YES;
        }
        if (wire == 0) {
            uint64_t v = 0; int sh = 0;
            while (p < len) {
                uint8_t c = b[p]; v |= (uint64_t)(c & 0x7f) << sh; p += 1;
                if (!(c & 0x80)) break;
                sh += 7;
            }
            *fieldOut = field; *wireOut = 0; *varOut = (NSInteger)v;
            *payloadOut = NULL; *payloadLenOut = 0; *pos = p;
            if (varOut) *varOut = (NSInteger)v;
            return YES;
        }
        return NO;   // groups and fixed width: none of these messages use them
    }
    return NO;
}

static NSString *SGProtoString(const uint8_t *b, NSUInteger len) {
    return [[NSString alloc] initWithBytes:b length:len encoding:NSUTF8StringEncoding];
}

// GetEntityResponse → item(1) → MetadataItem → track(4) → Track:
//   name(2), duration(7), external_id(10, repeated { type(1), id(2) })
static void SGExternalMetadataParse(NSData *answer, NSString **isrcOut, NSString **nameOut,
                                    NSString **originalTitleOut, NSInteger *durationOut) {
    if (!answer.length) return;
    const uint8_t *b = answer.bytes; NSUInteger len = answer.length, p = 0;
    NSUInteger f, pl; int w; const uint8_t *payload; NSInteger v;
    NSData *item = nil;
    while (SGProtoNext(b, len, &p, &f, &w, &payload, &pl, &v)) {
        if (f == 1 && w == 2) { item = [NSData dataWithBytes:payload length:pl]; break; }
    }
    if (!item) return;
    const uint8_t *ib = item.bytes; NSUInteger ilen = item.length; p = 0;
    NSData *track = nil;
    while (SGProtoNext(ib, ilen, &p, &f, &w, &payload, &pl, &v)) {
        if (f == 4 && w == 2) { track = [NSData dataWithBytes:payload length:pl]; break; }
    }
    if (!track) return;
    const uint8_t *tb = track.bytes; NSUInteger tlen = track.length; p = 0;
    while (SGProtoNext(tb, tlen, &p, &f, &w, &payload, &pl, &v)) {
        if (f == 2 && w == 2 && *nameOut == nil) *nameOut = SGProtoString(payload, pl);
        else if (f == 7 && w == 0 && *durationOut <= 0) *durationOut = v;
        else if (f == 27 && w == 2 && *originalTitleOut == nil)
            *originalTitleOut = SGProtoString(payload, pl);
        else if (f == 10 && w == 2) {
            // ExternalId { type(1), id(2) }: the isrc one is what the catalogs match by
            const uint8_t *eb = payload; NSUInteger elen = pl, ep = 0;
            NSString *type = nil, *identifier = nil;
            NSUInteger ef, epl; int ew; const uint8_t *epayload; NSInteger ev;
            while (SGProtoNext(eb, elen, &ep, &ef, &ew, &epayload, &epl, &ev)) {
                if (ef == 1 && ew == 2) type = SGProtoString(epayload, epl);
                else if (ef == 2 && ew == 2) identifier = SGProtoString(epayload, epl);
            }
            if (type && identifier && [type caseInsensitiveCompare:@"isrc"] == NSOrderedSame
                && *isrcOut == nil) *isrcOut = identifier;
        }
    }
}

// The metadata fetch itself: one GetEntity per track uri, answered on Spotify's own
// callback queue; a watchdog releases the caller if the transport never answers.
static NSMutableDictionary<NSString *, NSDictionary *> *sgTrackMeta;   // uri → {isrc, name}
static dispatch_once_t sgTrackMetaOnce;

static void SGExternalTrackMetaFetch(NSString *trackURI, void (^done)(NSString *isrc, NSString *name)) {
    dispatch_once(&sgTrackMetaOnce, ^{ sgTrackMeta = [NSMutableDictionary new]; });
    if (trackURI.length) {
        NSDictionary *remembered = sgTrackMeta[trackURI];
        if (remembered) { done(remembered[@"isrc"], remembered[@"name"]); return; }
    }
    id transport = sgCosmosTransport;
    if (!transport || !trackURI.length || ![trackURI hasPrefix:@"spotify:track:"]) {
        SGLog(@"external: the metadata call waits for Spotify's transport");
        done(nil, nil);
        return;
    }
    SGLog(@"external: the metadata call goes out");
    // GetEntityRequest { uri(1) }
    NSString *uri = trackURI;
    NSUInteger uriBytes = [uri lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    NSUInteger uriLenSize = 1 + (uriBytes >= 128 ? 1 : 0) + (uriBytes >= 16384 ? 1 : 0);
    NSMutableData *payload = [NSMutableData dataWithCapacity:2 + uriLenSize + uriBytes];
    uint8_t tag = 0x0a;
    [payload appendBytes:&tag length:1];
    NSUInteger remaining = uriBytes;
    while (remaining >= 128) { uint8_t c = (uint8_t)((remaining & 0x7f) | 0x80); [payload appendBytes:&c length:1]; remaining >>= 7; }
    uint8_t lastLen = (uint8_t)remaining;
    [payload appendBytes:&lastLen length:1];
    [payload appendData:[uri dataUsingEncoding:NSUTF8StringEncoding]];

    __block BOOL answered = NO;
    NSString *service = @"spotify.metadata_esperanto.proto.ClassicMetadataService";
    id call = nil;
    @try {
        call = [transport callSingle:service method:@"GetEntity" payload:payload
            onResponse:^(NSData *answer) {
                NSString *isrc = nil, *name = nil, *originalTitle = nil;
                NSInteger duration = 0;
                @try {
                    SGExternalMetadataParse(answer, &isrc, &name, &originalTitle, &duration);
                } @catch (NSException *exception) {
                    SGLog(@"external: the metadata answer did not parse (%@)", exception.reason ?: @"?");
                }
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (trackURI.length && (isrc.length || name.length))
                        sgTrackMeta[trackURI] = @{@"isrc": isrc ?: @"", @"name": name ?: @""};
                    if (isrc.length) SGLog(@"external: the metadata answered with the isrc %@", isrc);
                    else SGLog(@"external: the metadata answered without an isrc");
                    if (!answered) { answered = YES; done(isrc, name); }
                });
            }];
    } @catch (NSException *exception) {
        SGLog(@"external: the metadata call could not be made (%@)", exception.reason ?: @"?");
    }
    if (call) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                if (!answered) {
                    answered = YES;
                    SGLog(@"external: the metadata call timed out");
                    done(nil, nil);
                }
            });
    } else if (!answered) {
        answered = YES;
        done(nil, nil);
    }
}


@implementation SGExternalCoordinator {
    NSString *_uri;              // the song the current fetch/takeover belongs to
    NSString *_sessionDirectory;
    NSMutableDictionary<NSString *, NSDictionary *> *_sessionCache;
    NSMutableArray<NSString *> *_cacheOrder;
    NSString *_activeCacheKey;
    BOOL _gaveUp;                // the server had nothing for _uri; wait for the next song
    AVPlayer *_player;
    NSURL *_takeoverFile;
    BOOL _takenOver;
    BOOL _fetching;              // a resolve-download chain is in flight
    double _fileDuration;        // the taken-over file's length; the handback line for short files
    double _lastPosition;        // the last reported Spotify position, for repeat/restart detection
    BOOL _pendingPlay;           // the song was playing when the takeover began
    BOOL _pendingSeek;           // the takeover's seek lands once the item is ready
    BOOL _forceSync;             // a seek command arrived; the next report moves the file at once
    BOOL _statusObserved;
    BOOL _seekInFlight;
    BOOL _syncSeeking;
    double _seekLead;            // measured time a playing-file seek takes, added to the next target
    double _lastScrubFresh;      // Spotify's reported position at the last scrub alignment
    double _syncSampleTarget;    // last Spotify position the mirror trusted
    CFAbsoluteTime _syncSampleAt;
    int _syncStrikes;            // consecutive out-of-tolerance checks before a gentle correction
    CFAbsoluteTime _lastSyncCorrectionAt;
    CFAbsoluteTime _syncCooldownUntil;
    int _syncCorrectionStreak;
    NSTimer *_forceSyncTimer;
    uint64_t _seekCommandSerial;
    CFAbsoluteTime _seekCommandAt;
    CFAbsoluteTime _lastForcedSeekAt;
    NSTimer *_transportTimer;
    NSUInteger _transportGeneration;
    BOOL _transportPaused;
    BOOL _transportScheduled;
    BOOL _spotifyLowered;
    BOOL _pcmMode;               // the file replaces Spotify's mixer output inside the chain
    BOOL _pcmCapable;            // the active file can decode to stereo PCM for the chain
    double _pcmRate;             // the client rate the PCM source was built for
    CFAbsoluteTime _pcmRetryAt;  // throttle for restarting the PCM source after a route change
    CFAbsoluteTime _pcmSeekGuardUntil; // ignore inferred position jumps just after a seek
    double _pcmLastPosition;     // last reported Spotify position for inferred-jump detection
    CFAbsoluteTime _pcmLastReportAt;
    double _pcmLastSpeed;
    BOOL _pcmLastPaused;
    BOOL _pcmHavePosition;
    BOOL _successReported;      // the active entry was reported clean to the chain
    int _pcmDriftStrikes;       // consecutive sync checks the PCM source sat off target
    BOOL _fileIsFlac;            // a native FLAC file: the pipeline holds one more frame
    NSInteger _flacRate;         // the file's own STREAMINFO rate, for the status row
    double _flacSeconds;         // the file's own sample count over its rate
    BOOL _prefetching;           // the next track is being fetched for the cache
    NSString *_prefetchUri;      // the song the prefetch is bringing down
    NSURL *_retiredFile;         // a replaced file deleted once no player reads it
    NSInteger _playbackFailures; // item failures retried for this song
    NSString *_excludedSource;   // the source whose file just failed, skipped once

    NSMutableDictionary<NSString *, NSDate *> *_failedURIs;   // what recently came up empty
    SGAudioTier _takeoverTier;
    BOOL _swapping;              // moving between two external files without dropping to Spotify
    AVPlayer *_swapPlayer;       // the outgoing file while it fades out
    NSTimer *_swapTimer;
    NSTimer *_handoffTimer;      // silent preroll that lines the file up before its crossfade
    NSTimer *_fadeTimer;
    NSTimer *_syncTimer;
    float _fadeTarget;
    float _spotifyGain;
    void (^_fadeDone)(void);
    id _endObserver;             // the item-end handback, removed at teardown
    id _failedObserver;
    id _stalledObserver;
    NSUInteger _playbackGeneration;
    NSUInteger _generation;      // bumped on every teardown; stale async work checks it
}

static void *kItemStatusContext = &kItemStatusContext;

- (instancetype)init {
    self = [super init];
    if (!self) return nil;
    // The cache outlives the process: one folder under the data root, indexed in the
    // defaults. The old per-launch tmp sessions are cleared for good.
    NSURL *root = SGDataRoot(NSApplicationSupportDirectory);
    _sessionDirectory = root.path
        ? [root.path stringByAppendingPathComponent:@"ExternalAudio"]
        : [NSTemporaryDirectory() stringByAppendingPathComponent:@"ExternalAudio"];
    NSError *createError = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:_sessionDirectory
        withIntermediateDirectories:YES attributes:nil error:&createError]) {
        SGLog(@"external: could not create the cache folder (%@)",
            createError.localizedDescription ?: @"?");
    }
    NSString *legacy = [NSTemporaryDirectory() stringByAppendingPathComponent:@"ExternalAudio"];
    [NSFileManager.defaultManager removeItemAtPath:legacy error:nil];
    _sessionCache = [NSMutableDictionary dictionary];
    _cacheOrder = [NSMutableArray array];
    _failedURIs = [NSMutableDictionary dictionary];
    for (NSDictionary *entry in [NSUserDefaults.standardUserDefaults
            arrayForKey:SGKeyExternalAudioCacheIndex] ?: @[]) {
        if (![entry isKindOfClass:NSDictionary.class]) continue;
        NSString *key = [entry[@"key"] isKindOfClass:NSString.class] ? entry[@"key"] : nil;
        NSString *path = [entry[@"path"] isKindOfClass:NSString.class] ? entry[@"path"] : nil;
        if (!key.length || !path.length) continue;
        if (![NSFileManager.defaultManager fileExistsAtPath:path]) continue;
        if ([[path.pathExtension lowercaseString] isEqualToString:@"flac"]
            && !([entry[@"flacVersion"] isKindOfClass:NSNumber.class]
                && [entry[@"flacVersion"] integerValue] >= kSGExternalFlacCacheVersion))
            continue;
        NSMutableDictionary *restored = [entry mutableCopy];
        restored[@"file"] = [NSURL fileURLWithPath:path];
        _sessionCache[key] = restored;
        [_cacheOrder addObject:key];
    }
    // Files that the index does not name (a crash mid-download, an older build's naming)
    // are not part of the cache and only inflate the folder; sweep them at launch.
    NSMutableSet<NSString *> *indexed = [NSMutableSet set];
    for (NSString *key in _cacheOrder) {
        NSURL *file = _sessionCache[key][@"file"];
        if (file.path.length) [indexed addObject:file.path];
    }
    for (NSString *name in [NSFileManager.defaultManager
            contentsOfDirectoryAtPath:_sessionDirectory error:nil]) {
        NSString *path = [_sessionDirectory stringByAppendingPathComponent:name];
        if (![indexed containsObject:path])
            [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    }
    _spotifyGain = 1;
    return self;
}

// Writes the in-memory cache out as the persisted index, oldest first, and drops the
// least recently used entries (never the one playing) while the folder is over its cap.
// The records carry only property-list types: a stray NSURL here threw inside
// CFPreferences and took the app down the moment a takeover stored its entry.
- (void)persistCacheIndex {
    NSMutableArray *index = [NSMutableArray new];
    NSUInteger total = 0;
    for (NSString *key in _cacheOrder) {
        NSDictionary *entry = _sessionCache[key];
        NSURL *file = [entry[@"file"] isKindOfClass:NSURL.class] ? entry[@"file"] : nil;
        if (!file) continue;
        NSDictionary *attrs = [NSFileManager.defaultManager
            attributesOfItemAtPath:file.path error:nil];
        NSUInteger bytes = [attrs[NSFileSize] unsignedLongValue];
        total += bytes;
        [index addObject:@{
            @"key": key,
            @"path": file.path ?: @"",
            @"quality": [entry[@"quality"] isKindOfClass:NSString.class]
                ? entry[@"quality"] : @"",
            @"source": [entry[@"source"] isKindOfClass:NSString.class]
                ? entry[@"source"] : @"",
            @"tier": [entry[@"tier"] isKindOfClass:NSNumber.class]
                ? entry[@"tier"] : @(SGAudioTierNone),
            @"bytes": @(bytes),
            @"used": [NSDate date],
            @"flacVersion": [entry[@"flacVersion"] isKindOfClass:NSNumber.class]
                ? entry[@"flacVersion"] : @0,
        }];
    }
    while (total > kSGCacheByteCap && _cacheOrder.count > 1) {
        NSString *oldest = nil;
        for (NSString *key in _cacheOrder) {
            if (![key isEqualToString:_activeCacheKey]) { oldest = key; break; }
        }
        if (!oldest) break;
        NSDictionary *entry = _sessionCache[oldest];
        NSUInteger bytes = [entry[@"bytes"] isKindOfClass:NSNumber.class]
            ? [entry[@"bytes"] unsignedLongValue] : 0;
        total -= bytes;
        [self removeCacheEntryForKey:oldest deleteFile:YES];
        for (NSMutableDictionary *record in index)
            if ([record[@"key"] isEqualToString:oldest]) { [index removeObject:record]; break; }
    }
    [NSUserDefaults.standardUserDefaults setObject:index forKey:SGKeyExternalAudioCacheIndex];
}

- (NSString *)cacheKeyForURI:(NSString *)uri source:(NSString *)source {
    // The actual source that produced the file rides in the key, so one source's
    // cached file never answers the other source's request. The rung does not: a
    // cached file of the song serves it whatever rung is up next.
    return [NSString stringWithFormat:@"%@|%@|%@",
        source ?: @"", uri, SGExternalAudioServerBase()];
}

- (NSString *)cachedKeyForURI:(NSString *)uri {
    for (NSString *source in SGExternalSourceOrder()) {
        NSString *key = [self cacheKeyForURI:uri source:source];
        NSDictionary *cached = _sessionCache[key];
        if (!cached) continue;
        NSURL *file = [cached[@"file"] isKindOfClass:NSURL.class] ? cached[@"file"] : nil;
        if (file && [NSFileManager.defaultManager fileExistsAtPath:file.path]) return key;
        [self removeCacheEntryForKey:key deleteFile:NO];
    }
    return nil;
}

// Deletes a cached file now, unless a player still reads it as its current item: then
// it is kept until the takeover ends or the next item takes over, so playback is never
// pulled out from under AVPlayer.
- (void)retireFile:(NSURL *)file {
    if (!file || !file.isFileURL) return;
    if (_takeoverFile && [file.path isEqualToString:_takeoverFile.path]) {
        if (_retiredFile && ![_retiredFile.path isEqualToString:file.path])
            [NSFileManager.defaultManager removeItemAtURL:_retiredFile error:nil];
        _retiredFile = file;
        return;
    }
    [NSFileManager.defaultManager removeItemAtURL:file error:nil];
}

- (void)flushRetiredFile {
    if (!_retiredFile) return;
    NSURL *file = _retiredFile;
    _retiredFile = nil;
    [NSFileManager.defaultManager removeItemAtURL:file error:nil];
}

- (void)removeCacheEntryForKey:(NSString *)key deleteFile:(BOOL)deleteFile {
    if (!key.length) return;
    NSDictionary *entry = _sessionCache[key];
    NSURL *file = [entry[@"file"] isKindOfClass:NSURL.class] ? entry[@"file"] : nil;
    [_sessionCache removeObjectForKey:key];
    [_cacheOrder removeObject:key];
    if (deleteFile && file) [self retireFile:file];
    [self persistCacheIndex];
}

- (void)storeCacheEntry:(NSDictionary *)entry forKey:(NSString *)key {
    if (!key.length || !entry) return;
    NSDictionary *previous = _sessionCache[key];
    NSURL *oldFile = [previous[@"file"] isKindOfClass:NSURL.class] ? previous[@"file"] : nil;
    NSURL *newFile = [entry[@"file"] isKindOfClass:NSURL.class] ? entry[@"file"] : nil;
    if (oldFile && newFile && ![oldFile isEqual:newFile]) [self retireFile:oldFile];
    NSMutableDictionary *stored = [entry mutableCopy];
    if ([[newFile.pathExtension lowercaseString] isEqualToString:@"flac"])
        stored[@"flacVersion"] = @(kSGExternalFlacCacheVersion);
    _sessionCache[key] = stored;
    [_cacheOrder removeObject:key];
    [_cacheOrder addObject:key];
    [self persistCacheIndex];
}

// Empties the cache — the index and every file on disk; the one playing is unlinked the
// moment its player lets go, so a song mid-load is never made to fail.
- (void)clearCache {
    NSUInteger count = 0;
    unsigned long long bytes = 0;
    for (NSString *key in [_cacheOrder copy]) {
        NSDictionary *entry = _sessionCache[key];
        NSURL *file = [entry[@"file"] isKindOfClass:NSURL.class] ? entry[@"file"] : nil;
        if (file) {
            NSDictionary *attrs = [NSFileManager.defaultManager
                attributesOfItemAtPath:file.path error:nil];
            bytes += [attrs[NSFileSize] unsignedLongLongValue];
        }
        [self removeCacheEntryForKey:key deleteFile:YES];
        count++;
    }
    _activeCacheKey = nil;
    if (_takeoverFile) {
        [self retireFile:_takeoverFile];
        _takeoverFile = nil;
    }
    for (NSString *name in [NSFileManager.defaultManager
            contentsOfDirectoryAtPath:_sessionDirectory error:nil]) {
        NSString *path = [_sessionDirectory stringByAppendingPathComponent:name];
        if (_retiredFile && [path isEqualToString:_retiredFile.path]) continue;
        [NSFileManager.defaultManager removeItemAtPath:path error:nil];
    }
    SGExternalAudioSetStatus([NSString stringWithFormat:@"Cache: cleared (%lu entries, %.0f MB)",
        (unsigned long)count, bytes / 1024.0 / 1024.0]);
    SGLog(@"external: the cache is cleared (%lu entries, %llu bytes)",
        (unsigned long)count, bytes);
    // the prefetch holds off for a while, so the cleared state stays visible
    sgCacheClearGrace = [NSDate dateWithTimeIntervalSinceNow:90];
}

- (void)discardCurrentCacheEntry {
    if (_activeCacheKey.length) [self removeCacheEntryForKey:_activeCacheKey deleteFile:NO];
    _activeCacheKey = nil;
    if (_takeoverFile) [NSFileManager.defaultManager removeItemAtURL:_takeoverFile error:nil];
}

- (void)startPlaybackForState:(SPTPlayerState *)state attempt:(int)attempt {
    if (SGPlayerPlaybackIsRemote()) return;
    NSString *cacheKey = [self cachedKeyForURI:_uri];
    if (cacheKey) {
        NSDictionary *cached = _sessionCache[cacheKey];
        NSURL *file = [cached[@"file"] isKindOfClass:NSURL.class] ? cached[@"file"] : nil;
        _fetching = NO;
        _activeCacheKey = cacheKey;
        SGExternalAudioSetStatus(@"Cache: reusing session audio");
        [self takeOver:file tier:[cached[@"tier"] integerValue] cacheKey:cacheKey];
        // playing from the cache is exactly when the next track wants fetching
        [self schedulePrefetch];
        return;
    }
    [self fetchAndTakeOver:state attempt:attempt];
}

// While one song plays from the cache, the next one is fetched into it: the track
// change then starts from the cache instead of the server. The queue's own next track
// names itself; nothing here touches the playing file.
- (void)schedulePrefetch {
    if (!SGInt(SGKeyExternalAudioPrefetch, 1)) return;
    __weak typeof(self) weakSelf = self;
    NSUInteger generation = _generation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
            SGExternalCoordinator *strong = weakSelf;
            if (strong && [strong isCurrentGeneration:generation]) [strong prefetchNextTrack];
        });
}

- (void)prefetchNextTrack {
    if (SGPlayerPlaybackIsRemote()) return;
    if (_prefetching || _fetching) return;
    if (!SGInt(SGKeyExternalAudioPrefetch, 1)) return;
    if (SGInt(SGKeyExternalAudioWiFiOnly, 1) && !sgExternalNotExpensive) return;
    // Prefetch is optional traffic: skip it in Low Power Mode, on a constrained link or
    // once the phone is hot, the current song still fetches normally.
    if (NSProcessInfo.processInfo.lowPowerModeEnabled || sgExternalConstrained
        || NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious) return;
    NSDate *grace = sgCacheClearGrace;
    if (grace && [grace timeIntervalSinceDate:NSDate.date] > 0) return;   // just cleared
    SPTPlayerState *state = SGPlayerState();
    if (!state || state.isPaused || !state.isPlaying) return;
    NSString *uri = SGURIString(state.track.URI);
    if (!uri.length || ![uri isEqualToString:_uri]) return;
    SPTPlayerTrack *next = SGPlayerUpNextIn(state);
    NSString *nextUri = SGURIString(next.URI);
    NSString *nextTitle = next.trackTitle;
    if (!nextUri.length || !nextTitle.length || [nextUri isEqualToString:uri]) return;
    if ([self cachedKeyForURI:nextUri]) return;   // already here
    NSDate *nextEmpty = _failedURIs[nextUri];
    if (nextEmpty && -[nextEmpty timeIntervalSinceNow] < kSGEmptyTrackTTL) return;
    _prefetching = YES;
    _prefetchUri = nextUri;
    NSString *artist = next.artistName ?: @"";
    SGLog(@"external: prefetching %@ — %@", nextTitle, artist);
    __weak typeof(self) weakSelf = self;
    // the prefetch consults the metadata cache the same way the on-demand fetch does,
    // so both carry the ISRC and match the same catalog entry
    SGExternalTrackMetaFetch(nextUri, ^(NSString *isrc, NSString *metaName) {
        SGExternalCoordinator *strong = weakSelf;
        if (!strong || !strong->_prefetching) return;
        SGExternalFetchStreamForTrack(nextUri, nextTitle, artist, @"", isrc ?: @"", 0,
            SGExternalAudioPreferredQuality(), nil,
            ^(SGExternalStream *stream, NSString *error) {
                SGExternalCoordinator *strong = weakSelf;
                if (!strong) return;
                if (!stream) {
                    strong->_prefetching = NO;
                    strong->_prefetchUri = nil;
                    // A prefetch chain failure must not block an on-demand fetch when the
                    // song actually starts playing. Record it only as a prefetch skip so the
                    // next prefetch attempt is suppressed, but the real playback still tries.
                    if (nextUri.length) strong->_failedURIs[nextUri] = [NSDate date];
                    SGLog(@"external: prefetch found nothing (%@)", error);
                    [strong handOverFromPrefetch:nextUri];
                    return;
                }
                [strong prefetchStore:stream uri:nextUri];
            });
    });
}

// The prefetched file lands in the cache under the next track's own key; nothing plays.
- (void)prefetchStore:(SGExternalStream *)stream uri:(NSString *)nextUri {
    NSString *source = stream.source.length ? stream.source : @"geeked";
    NSURL *file = [self cacheFileForURI:nextUri codec:stream.codec source:source];
    void (^stored)(NSURL *) = ^(NSURL *playable) {
        SGAudioTier tier = SGExternalTierForQuality(stream.quality);
        NSString *cacheKey = [self cacheKeyForURI:nextUri source:source];
        [self storeCacheEntry:@{
            @"file": playable,
            @"quality": stream.quality ?: @"",
            @"source": source,
            @"tier": @(tier)
        } forKey:cacheKey];
        _prefetching = NO;
        _prefetchUri = nil;
        SGLog(@"external: prefetch ready — %@", stream.quality);
        // the prefetched song is the one playing now: move the sound over from the cache
        SPTPlayerState *state = SGPlayerState();
        NSString *playing = state ? SGURIString(state.track.URI) : nil;
        if (state && state.isPlaying && !state.isPaused && !SGPlayerPlaybackIsRemote()
            && [playing isEqualToString:nextUri]
            && !_takenOver && !_swapping && !_fetching
            && [SGURIString(state.track.URI) isEqualToString:_uri]) {
            SGExternalAudioSetStatus(@"Cache: prefetch ready");
            [self startPlaybackForState:state attempt:0];
        }
    };
    if ([stream.url isFileURL]) {
        [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        if ([NSFileManager.defaultManager moveItemAtURL:stream.url toURL:file error:nil])
            stream.url = file;
        NSURL *playable = SGExternalFlacRenamed(SGExternalFlacNormalized(stream, stream.url));
        if (!SGExternalFilePlayable(playable)) {
            _prefetching = NO;
            _prefetchUri = nil;
            SGLog(@"external: prefetch did not produce playable audio");
            if (playable) [NSFileManager.defaultManager removeItemAtURL:playable error:nil];
            [self handOverFromPrefetch:nextUri];
            return;
        }
        stored(playable);
        return;
    }
    __weak typeof(self) weakSelf = self;
    [[[self downloadSessionForStream:stream] downloadTaskWithURL:stream.url
        completionHandler:^(NSURL *location, NSURLResponse *response, NSError *err) {
            NSInteger status = ((NSHTTPURLResponse *)response).statusCode ?: -1;
            // The download task's temporary file at `location` is only valid for the
            // duration of this callback. Move and inspect it synchronously here instead
            // of deferring to the main queue, where the system may already have deleted
            // it — that race made every prefetch download fail to land in the cache.
            NSURL *playable = nil;
            NSError *moveError = nil;
            if ((status == 200 || status == 206) && location) {
                [NSFileManager.defaultManager removeItemAtURL:file error:nil];
                if ([NSFileManager.defaultManager moveItemAtURL:location toURL:file error:&moveError])
                    playable = file;
                else {
                    NSError *copyError = nil;
                    if ([NSFileManager.defaultManager copyItemAtURL:location toURL:file
                                                              error:&copyError])
                        playable = file;
                    else
                        SGLog(@"external: prefetch did not land (%@ / %@)",
                            moveError.localizedDescription ?: @"?",
                            copyError.localizedDescription ?: @"?");
                }
                if (playable)
                    playable = SGExternalFlacRenamed(SGExternalFlacNormalized(stream, playable));
                if (!playable || !SGExternalFilePlayable(playable)) {
                    SGLog(@"external: prefetch file was not playable audio");
                    if (playable) [NSFileManager.defaultManager removeItemAtURL:playable error:nil];
                    playable = nil;
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                SGExternalCoordinator *strong = weakSelf;
                if (!strong) return;
                if (status != 200 && status != 206) {
                    strong->_prefetching = NO;
                    strong->_prefetchUri = nil;
                    SGLog(@"external: prefetch download answered %ld", (long)status);
                    [strong handOverFromPrefetch:nextUri];
                    return;
                }
                if (!playable) {
                    strong->_prefetching = NO;
                    strong->_prefetchUri = nil;
                    [strong handOverFromPrefetch:nextUri];
                    return;
                }
                stored(playable);
            });
        }] resume];
}

// A prefetch that ended while its song became the current one: the normal playback
// path takes over (a cache hit when the prefetch landed, a fresh fetch when it failed).
- (void)handOverFromPrefetch:(NSString *)nextUri {
    if (SGPlayerPlaybackIsRemote()) return;
    SPTPlayerState *state = SGPlayerState();
    if (!state || state.isPaused || !state.isPlaying) return;
    NSString *playing = SGURIString(state.track.URI);
    if (!playing.length || ![playing isEqualToString:nextUri] || ![playing isEqualToString:_uri])
        return;
    if (_takenOver || _swapping || _fetching) return;
    [self startPlaybackForState:state attempt:0];
}

// A fetch that waited for Wi-Fi tries again the moment the network becomes affordable.
- (void)retryAfterNetworkChange {
    if (SGPlayerPlaybackIsRemote()) return;
    if (!_gaveUp || _takenOver || _fetching || _swapping || !_uri) return;
    if (!SGHidden(SGKeyExternalAudio)) return;
    SPTPlayerState *state = SGPlayerState();
    if (!state || state.isPaused || !state.isPlaying) return;
    NSString *uri = SGURIString(state.track.URI);
    if (!uri.length || ![uri isEqualToString:_uri]) return;
    _gaveUp = NO;
    [self startPlaybackForState:state attempt:0];
}

// The position Spotify's player is at right now: its reports stamp a position and it runs
// on from there at the playback speed (SPTPlayer.h), so the property is already live.
- (double)mirrorTarget {
    SPTPlayerState *state = SGPlayerState();
    if (!state) return NAN;
    return SGSingSourcePosition(state);
}

// How far ahead of the reported position the file's clock should sit: the same timing as the
// EC-3 ladder. Native FLAC files start below zero — their sound runs ahead of the clock, so
// the clock must sit behind Spotify for the two sounds to meet.
- (double)playLead {
    double base = kSGPlayLead;
    if (_fileIsFlac) base -= kSGFlacPipelineSkew;
    return MIN(MAX(base, _fileIsFlac ? -0.7 : -0.2), 0.5);
}

// The cache file for one song, named after what it is rather than when it came: a
// refetch overwrites its own file, and the entry survives a relaunch.
- (NSURL *)cacheFileForURI:(NSString *)uri codec:(NSString *)codec source:(NSString *)source {
    // a FLAC item comes back as a native FLAC file; everything else as fragmented MP4.
    // The codec label is the source's spelling, and sources have been seen to spell it
    // "FLAC" — the content sniff at takeover is what actually decides the pipeline.
    BOOL flac = codec.length && [codec caseInsensitiveCompare:@"flac"] == NSOrderedSame;
    NSString *ext = flac ? @"flac" : @"mp4";
    NSString *key = [NSString stringWithFormat:@"%@|%@", uri ?: @"", source ?: @""];
    // A fresh name for every download: a refetch or quality change never overwrites the
    // file a player is still reading (which is what made AVPlayer fail mid-song), and the
    // old entry is retired only once that player has stopped.
    NSString *nonce = [NSUUID.UUID.UUIDString lowercaseString];
    nonce = [[nonce componentsSeparatedByString:@"-"] firstObject] ?: @"0";
    NSString *name = [NSString stringWithFormat:@"%@-%lu-%@.%@",
        (source ?: @"src").lowercaseString, (unsigned long)key.hash, nonce, ext];
    return [NSURL fileURLWithPath:[_sessionDirectory stringByAppendingPathComponent:name]];
}

- (void)dropLastTrack {
    _uri = nil;
    _gaveUp = NO;
    _playbackFailures = 0;
    _excludedSource = nil;
    _lastPosition = 0;
    [self endTakeover];
}

// Spotify Connect is playing on another device: the external file belongs to this iPhone's
// render chain, so a local AVPlayer or PCM source would sound here alongside the remote
// device. Drop the session and any in-flight fetch/prefetch until playback returns local.
- (void)stopForRemotePlayback {
    BOOL prefetching = _prefetching;
    _prefetching = NO;
    _prefetchUri = nil;
    if (!prefetching && !_uri && !_takenOver && !_swapping && !_fetching && !_pcmMode && !_player)
        return;
    SGLog(@"external: playback moved to another device; stopping local external audio");
    [self dropLastTrack];
}

- (NSUInteger)advanceGeneration {
    @synchronized (self) {
        return ++_generation;
    }
}

- (BOOL)isCurrentGeneration:(NSUInteger)generation {
    @synchronized (self) {
        return _generation == generation;
    }
}

- (void)retryOrGiveUp:(NSUInteger)generation attempt:(int)attempt
                 file:(NSURL *)file reason:(NSString *)reason {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self isCurrentGeneration:generation]) return;
        self->_fetching = NO;
        if (file) [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        SPTPlayerState *state = SGPlayerState();
        BOOL samePlayingTrack = state && state.isPlaying && !state.isPaused
            && [SGURIString(state.track.URI) isEqualToString:self->_uri];
        if (attempt < 2 && samePlayingTrack) {
            SGExternalAudioSetStatus([NSString stringWithFormat:
                @"Media: retry %d after %@", attempt + 1, reason]);
            SGLog(@"external: %@; asking for a fresh source", reason);
            [self fetchAndTakeOver:state attempt:attempt + 1];
            return;
        }
        if (attempt >= 2) self->_gaveUp = YES;
        SGExternalAudioSetStatus([NSString stringWithFormat:@"Media: %@", reason]);
        SGLog(@"external: %@; Spotify continues", reason);
    });
}

- (void)giveUpCurrentFile:(NSUInteger)generation file:(NSURL *)file reason:(NSString *)reason {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![self isCurrentGeneration:generation]) return;
        self->_fetching = NO;
        self->_gaveUp = YES;
        if (file) [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        SGExternalAudioSetStatus([NSString stringWithFormat:@"Media: %@", reason]);
        SGLog(@"external: %@; Spotify continues", reason);
    });
}

// The completion runs only after the fade, so pause cannot cut off the last buffer.
- (void)fadePlayer:(AVPlayer *)player to:(float)target duration:(NSTimeInterval)duration
              done:(void (^)(void))done {
    [_fadeTimer invalidate];
    _fadeTimer = nil;
    void (^previous)(void) = _fadeDone;
    _fadeDone = nil;
    if (previous) previous();
    _fadeTarget = target;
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
    __weak typeof(self) weakSelf = self;
    _fadeTimer = [NSTimer timerWithTimeInterval:1.0 / 120.0 repeats:YES block:^(NSTimer *timer) {
        SGExternalCoordinator *strong = weakSelf;
        if (!strong) {
            [timer invalidate];
            return;
        }
        double t = (CFAbsoluteTimeGetCurrent() - start) / MAX(duration, 0.01);
        if (t >= 1 || !player) {
            player.volume = target;
            [timer invalidate];
            if (timer == strong->_fadeTimer) strong->_fadeTimer = nil;
            void (^completion)(void) = strong->_fadeDone;
            strong->_fadeDone = nil;
            if (completion) completion();
            return;
        }
        player.volume = from + (target - from) * (float)t;
    }];
    [NSRunLoop.mainRunLoop addTimer:_fadeTimer forMode:NSRunLoopCommonModes];
}

// Spotify's own gain glides on the same clock as the file's volume, so a handover is one
// crossfade rather than a cut followed by a fade-in. The render thread slews to the target, so
// publishing it once is enough and reaches the level in the requested duration.
- (void)fadeSpotifyGainTo:(float)target duration:(NSTimeInterval)duration {
    target = fmaxf(0, fminf(target, 1));
    if (fabsf(target - _spotifyGain) < 0.001f) {
        _spotifyGain = target;
        return;
    }
    _spotifyGain = target;
    SGPlayerSetGainRamp(target, duration);
}

// While the external file holds the sound, Spotify's own gain must stay down: a route
// change or another feature's fade can lift it, and then both copies of the song sound
// at once. Re-publishing a target that already holds costs nothing (the render's
// envelope only re-arms when the stored bits change); a lifted gain comes back down
// within one sync tick.
- (void)reassertSpotifyMute {
    if (!_spotifyLowered || !_takenOver || _pcmMode) return;
    SGPlayerSetGainRamp(0, kSGPauseFade);
}

- (void)startSyncTimer {
    [_syncTimer invalidate];
    __weak typeof(self) weakSelf = self;
    _syncTimer = [NSTimer timerWithTimeInterval:0.2 repeats:YES block:^(NSTimer *timer) {
        SGExternalCoordinator *strong = weakSelf;
        if (!strong) {
            [timer invalidate];
            return;
        }
        if (strong->_forceSync || strong->_fadeTimer || strong->_handoffTimer) return;
        if (strong->_pcmMode) {
            [strong ensurePCMSource];
            return;
        }
        [strong reassertSpotifyMute];
        [strong syncTakenOverPlayerForce:NO];
    }];
    [NSRunLoop.mainRunLoop addTimer:_syncTimer forMode:NSRunLoopCommonModes];
}

- (void)stopSyncTimer {
    [_syncTimer invalidate];
    _syncTimer = nil;
}

- (void)cancelHandoff {
    [_handoffTimer invalidate];
    _handoffTimer = nil;
}

- (void)endTakeover {
    [self endTakeoverQuick:NO];
}

- (void)endTakeoverQuick:(BOOL)quick {
    [self advanceGeneration];
    _playbackGeneration++;
    [self cancelHandoff];
    [self stopPCMSource];
    _pcmCapable = NO;
    _pcmRate = 0;
    _pcmRetryAt = 0;
    _pcmSeekGuardUntil = 0;
    _pcmHavePosition = NO;
    _successReported = NO;
    _pcmDriftStrikes = 0;
    [self stopSyncTimer];
    [_forceSyncTimer invalidate];
    _forceSyncTimer = nil;
    [_transportTimer invalidate];
    _transportTimer = nil;
    _transportScheduled = NO;
    _transportGeneration++;
    _transportPaused = NO;
    _takenOver = NO;
    _fetching = NO;
    _pendingPlay = NO;
    _pendingSeek = NO;
    _seekInFlight = NO;
    _syncSeeking = NO;
    _forceSync = NO;
    _syncSampleAt = 0;
    _syncStrikes = 0;
    _syncCooldownUntil = 0;
    _syncCorrectionStreak = 0;
    _lastSyncCorrectionAt = 0;
    _fileDuration = 0;
    _fileIsFlac = NO;
    _flacRate = 0;
    _flacSeconds = 0;
    _takeoverTier = SGAudioTierNone;
    _swapping = NO;
    if (_swapTimer) {
        [_swapTimer invalidate];
        _swapTimer = nil;
    }
    if (_swapPlayer) {
        [_swapPlayer pause];
        _swapPlayer = nil;
    }
    SGAudioQualitySetExternalTier(SGAudioTierNone);
    if (_endObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_endObserver];
        _endObserver = nil;
    }
    if (_failedObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_failedObserver];
        _failedObserver = nil;
    }
    if (_stalledObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_stalledObserver];
        _stalledObserver = nil;
    }
    AVPlayer *player = _player;
    _player = nil;
    _takeoverFile = nil;
    _activeCacheKey = nil;
    NSTimeInterval duration = quick ? kSGHandoffQuickFade : 0.25;
    if (_spotifyLowered) {
        _spotifyLowered = NO;
        [self fadeSpotifyGainTo:1 duration:duration];
    }
    BOOL fading = NO;
    if (player) {
        if (_statusObserved) {
            [player.currentItem removeObserver:self forKeyPath:@"status"
                                       context:kItemStatusContext];
            _statusObserved = NO;
        }
        if (player.rate != 0) {
            fading = YES;
            [self fadePlayer:player to:0 duration:duration done:^{ [player pause]; }];
        } else {
            [player pause];
        }
    }
    NSURL *retired = _retiredFile;
    _retiredFile = nil;
    if (retired) {
        if (fading) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                (int64_t)((duration + 0.2) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    [NSFileManager.defaultManager removeItemAtURL:retired error:nil];
                });
        } else {
            [NSFileManager.defaultManager removeItemAtURL:retired error:nil];
        }
    }
}

// The takeover works for a local cache file: the format is read from the file's
// own bytes (the content sniff), the codec argument kept for callers that know it.
- (void)takeOverMedia:(NSURL *)media codec:(NSString *)codec tier:(SGAudioTier)tier
              cacheKey:(NSString *)cacheKey {
    [self cancelHandoff];
    [self stopPCMSource];
    _pcmCapable = NO;
    _pcmRate = 0;
    _pcmRetryAt = 0;
    _pcmSeekGuardUntil = 0;
    _pcmHavePosition = NO;
    _successReported = NO;
    _pcmDriftStrikes = 0;
    if (_swapTimer) {
        [_swapTimer invalidate];
        _swapTimer = nil;
    }
    if (_swapPlayer) {
        [_swapPlayer pause];
        _swapPlayer = nil;
    }
    _swapping = NO;
    SPTPlayerState *state = SGPlayerState();
    BOOL paused = state.isPaused || !state.isPlaying;
    double position = state ? SGSingSourcePosition(state) : 0;
    if (position < 0) position = 0;
    _player = [AVPlayer playerWithURL:media];
    _player.actionAtItemEnd = AVPlayerActionAtItemEndPause;
    // A native FLAC file does not ride the pipeline the MP4 containers do — the lead
    // compensates its skew — so the format is read from the file itself rather than
    // the name: a source's codec label or a cache entry's extension has drifted before.
    // STREAMINFO, right behind the header, also names the file's own clock for the log:
    // a length off the Spotify track's is a different master, a matching one leaves the
    // pipeline skew as the only offset.
    NSData *flacHead = [NSData dataWithContentsOfFile:media.path
        options:NSDataReadingMappedIfSafe error:nil];
    _fileIsFlac = flacHead.length >= 26 && memcmp(flacHead.bytes, "fLaC", 4) == 0;
    _flacRate = 0;
    _flacSeconds = 0;
    if (_fileIsFlac) {
        const unsigned char *b = flacHead.bytes;
        NSInteger rate = (b[18] << 12) | (b[19] << 4) | (b[20] >> 4);
        NSInteger block = (b[10] << 8) | b[11];
        long long total = ((long long)(b[21] & 0x0F) << 32) | ((long long)b[22] << 24)
            | ((long long)b[23] << 16) | ((long long)b[24] << 8) | b[25];
        _flacRate = rate;
        _flacSeconds = rate > 0 ? (double)total / rate : 0.0;
        SGLog(@"external: the FLAC decodes at %ld Hz, %ld-sample blocks, %lld samples (%.1f s)",
            (long)rate, (long)block, total, _flacSeconds);
    }
    _fileDuration = CMTimeGetSeconds(_player.currentItem.duration);  // NaN until the item loads
    // A seek on an item that is not ready yet is dropped, which played songs from the
    // beginning: the player waits paused for the item to become ready, seeks then, and
    // only then starts (or stays paused, for a paused song).
    _pendingPlay = !paused;
    _pendingSeek = YES;
    _seekInFlight = NO;
    _syncSeeking = NO;
    _forceSync = NO;
    _seekLead = kSGSeekLeadGuess;
    _lastForcedSeekAt = 0;
    _syncSampleAt = 0;
    _syncStrikes = 0;
    _syncCooldownUntil = 0;
    _syncCorrectionStreak = 0;
    _lastSyncCorrectionAt = 0;
    [_forceSyncTimer invalidate];
    _forceSyncTimer = nil;
    [_transportTimer invalidate];
    _transportTimer = nil;
    _transportScheduled = NO;
    _transportPaused = NO;
    _transportGeneration++;
    _takeoverTier = tier;
    _player.volume = 0;
    _takenOver = YES;
    _takeoverFile = media.isFileURL ? media : nil;
    _activeCacheKey = cacheKey;
    [self startSyncTimer];
    [_player.currentItem addObserver:self forKeyPath:@"status"
                             options:NSKeyValueObservingOptionNew
                             context:kItemStatusContext];
    _statusObserved = YES;
    _endObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
        object:_player.currentItem queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *note) {
            if (!self->_takenOver) return;
            SPTPlayerState *state = SGPlayerState();
            double position = state ? SGSingSourcePosition(state) : 0;
            double trackSeconds = state ? state.duration : 0;
            double fileSeconds = self->_fileDuration;
            // A file shorter than the Spotify track (a different master or a truncated
            // transcript) ends while the song still has minutes left: that is not the
            // end of the song, it is a bad file to replace, not to leave Spotify on.
            BOOL early = trackSeconds > 5.0
                && ((fileSeconds > 0 && fileSeconds < trackSeconds - 2.5)
                    || (fileSeconds <= 0 && position > 2.0 && position < trackSeconds - 2.5));
            SGExternalAudioSetStatus([NSString stringWithFormat:
                @"AVPlayer: file ended at %.1f s (track %.1f s)", fileSeconds, trackSeconds]);
            SGLog(@"external: the file ended at %.1f s of %.1f s (%@); %@",
                fileSeconds, trackSeconds, early ? @"early" : @"track end",
                early ? @"asking for another source" : @"Spotify finishes the song");
            if (early) {
                NSString *source = [self activeSource];
                [self reportSourceFailureForActiveEntry];
                [self discardCurrentCacheEntry];
                self->_gaveUp = YES;
                [self endTakeover];
                if (![self retryCurrentSongWithoutSource:source])
                    SGLog(@"external: the early file was not replaced; Spotify finishes the song");
                return;
            }
            self->_gaveUp = YES;
            [self endTakeover];
        }];
    _failedObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification
        object:_player.currentItem queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *note) {
            if (!self->_takenOver) return;
            NSError *error = note.userInfo[AVPlayerItemFailedToPlayToEndTimeErrorKey];
            [self playbackFileFailed:error];
        }];
    _stalledObserver = [NSNotificationCenter.defaultCenter
        addObserverForName:AVPlayerItemPlaybackStalledNotification
        object:_player.currentItem queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *note) {
            if (!self->_takenOver) return;
            double current = CMTimeGetSeconds(self->_player.currentTime);
            SGExternalAudioSetStatus([NSString stringWithFormat:
                @"AVPlayer: stalled at %.1f / %.1f s", current, self->_fileDuration]);
        }];
    SGLog(@"external: the sound moved over at %.1f s%s (%@)", position, paused ? " (paused)" : "",
        media.isFileURL ? media.path : media.absoluteString);
}

// The local-file form: the format comes from the file's own bytes.
- (void)takeOver:(NSURL *)file tier:(SGAudioTier)tier cacheKey:(NSString *)cacheKey {
    [self takeOverMedia:file codec:nil tier:tier cacheKey:cacheKey];
}

// Moves from the file now playing to a freshly downloaded (or cached) file without giving Spotify
// back its gain. The outgoing file fades out, then the incoming file takes over at Spotify's live
// position and fades in; sync is re-established by takeOver on the same clock.
- (void)replacePlaybackWithMedia:(NSURL *)media codec:(NSString *)codec tier:(SGAudioTier)tier
                          cacheKey:(NSString *)cacheKey {
    if (!_takenOver || !_player) {
        [self takeOverMedia:media codec:codec tier:tier cacheKey:cacheKey];
        return;
    }
    AVPlayer *outgoing = _player;
    NSString *uri = [_uri copy];
    BOOL wasPCM = _pcmMode;
    [self cancelHandoff];
    [self stopPCMSource];
    _pcmCapable = NO;
    _pcmRate = 0;
    _pcmRetryAt = 0;
    _pcmSeekGuardUntil = 0;
    _pcmHavePosition = NO;
    _successReported = NO;
    _pcmDriftStrikes = 0;
    _swapping = YES;
    _fetching = NO;
    NSUInteger swapGeneration = [self advanceGeneration];
    [self stopSyncTimer];
    [_fadeTimer invalidate];
    _fadeTimer = nil;
    _fadeDone = nil;
    _fadeTarget = 0;
    [_forceSyncTimer invalidate];
    _forceSyncTimer = nil;
    [_transportTimer invalidate];
    _transportTimer = nil;
    _transportScheduled = NO;
    _transportPaused = NO;
    _transportGeneration++;
    _takenOver = NO;
    _pendingPlay = NO;
    _pendingSeek = NO;
    _seekInFlight = NO;
    _syncSeeking = NO;
    _forceSync = NO;
    _syncSampleAt = 0;
    _syncStrikes = 0;
    _syncCooldownUntil = 0;
    _syncCorrectionStreak = 0;
    _lastSyncCorrectionAt = 0;
    _fileDuration = 0;
    _fileIsFlac = NO;
    _flacRate = 0;
    _flacSeconds = 0;
    if (_endObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_endObserver];
        _endObserver = nil;
    }
    if (_failedObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_failedObserver];
        _failedObserver = nil;
    }
    if (_stalledObserver) {
        [NSNotificationCenter.defaultCenter removeObserver:_stalledObserver];
        _stalledObserver = nil;
    }
    if (_statusObserved && outgoing) {
        [outgoing.currentItem removeObserver:self forKeyPath:@"status" context:kItemStatusContext];
        _statusObserved = NO;
    }
    _player = nil;
    _takeoverFile = nil;
    _activeCacheKey = nil;
    _swapPlayer = outgoing;
    __weak typeof(self) weakSelf = self;
    void (^finish)(void) = ^{
        SGExternalCoordinator *strong = weakSelf;
        if (!strong) return;
        AVPlayer *old = strong->_swapPlayer;
        strong->_swapPlayer = nil;
        if (old) [old pause];
        [strong flushRetiredFile];
        if (strong->_generation != swapGeneration || !strong->_swapping
            || ![strong->_uri isEqualToString:uri]) return;
        strong->_swapping = NO;
        if (strong->_swapTimer) {
            [strong->_swapTimer invalidate];
            strong->_swapTimer = nil;
        }
        [strong takeOverMedia:media codec:codec tier:tier cacheKey:cacheKey];
    };
    if (outgoing.rate != 0 && !wasPCM) {
        float from = outgoing.volume;
        CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
        NSTimer *timer = [NSTimer timerWithTimeInterval:1.0 / 120.0 repeats:YES block:^(NSTimer *t) {
            SGExternalCoordinator *strong = weakSelf;
            if (!strong || strong->_swapPlayer != outgoing) {
                [t invalidate];
                [outgoing pause];
                return;
            }
            double progress = (CFAbsoluteTimeGetCurrent() - start) / MAX(kSGHandoffQuickFade, 0.01);
            if (progress >= 1) {
                outgoing.volume = 0;
                [t invalidate];
                if (strong->_swapTimer == t) strong->_swapTimer = nil;
                finish();
                return;
            }
            outgoing.volume = from * (float)(1 - progress);
        }];
        _swapTimer = timer;
        [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
    } else {
        [outgoing pause];
        finish();
    }
}

// The local-file form: the format comes from the file's own bytes.
- (void)replacePlaybackWithFile:(NSURL *)file tier:(SGAudioTier)tier cacheKey:(NSString *)cacheKey {
    [self replacePlaybackWithMedia:file codec:nil tier:tier cacheKey:cacheKey];
}

- (void)reloadForQualitySwitch:(SPTPlayerState *)state {
    if (!state) return;
    NSString *uri = SGURIString(state.track.URI);
    if (!uri.length || ![uri isEqualToString:_uri]) return;
    if (_swapping) [self endTakeoverQuick:YES];
    _gaveUp = NO;
    _playbackFailures = 0;
    _excludedSource = nil;
    // the rung order changed: the song is fetched again under the new order, whatever
    // the cache already holds
    [self fetchAndTakeOver:state attempt:0];
}

- (BOOL)isPlayingExternally {
    return _takenOver || _swapping;
}

- (NSInteger)playingQuality {
    if (!_takenOver && !_swapping) return SGExternalAudioQualityNone;
    return SGExternalMenuQualityForTier(_takeoverTier);
}

// The chip pick fronts its rung on the stored ladder (and switches it on) — the next
// fetch starts there.
static NSString *SGExternalRungForQuality(NSInteger quality) {
    switch (quality) {
        case SGExternalAudioQualityHiResLossless: return @"HI_RES_LOSSLESS";
        case SGExternalAudioQualityLossless: return @"LOSSLESS";
        case SGExternalAudioQualityHigh: return @"HIGH";
        default: return @"DOLBY_ATMOS";
    }
}

- (void)selectQuality:(NSInteger)quality {
    if (quality < SGExternalAudioQualityDolbyAtmos || quality > SGExternalAudioQualityHigh) return;
    NSString *rung = SGExternalRungForQuality(quality);
    NSString *effective = SGExternalChainRungOverride() ?: SGExternalAudioLadderRead().firstObject;
    if ([effective isEqualToString:rung]) {
        // Already the lead rung. A lower fallback in place (the server had no Atmos, say)
        // is not settled yet: picking the lead rung again asks for it anew.
        BOOL inFlight = (_fetching || _swapping) && !_gaveUp;
        BOOL playing = _takenOver && !_fetching && !_swapping && !_gaveUp
            && [self playingQuality] == quality;
        if (inFlight || playing) return;
    }
    // the chip pick is transient: the stored order stays as the settings page wrote it
    SGExternalChainSetRungOverride(rung);
    SPTPlayerState *state = SGPlayerState();
    if (!state) return;
    BOOL enabled = SGHidden(SGKeyExternalAudio);
    NSString *uri = SGURIString(state.track.URI);
    if (!enabled || !uri.length || ![uri isEqualToString:_uri]) return;
    if (SGFlag(SGKeyLossless, NO)) return;
    if (!_takenOver && !_fetching && !_swapping && !_player) {
        _gaveUp = NO;
        if (state.isPlaying && !state.isPaused) [self startPlaybackForState:state attempt:0];
        return;
    }
    [self reloadForQualitySwitch:state];
}

// The file is already running silently while Spotify keeps playing. Wait until its clock is
// really advancing, line it up with Spotify's live position again (taking the start-up delay
// of play out of the offset), then crossfade both aligned copies together. If a pause starts
// while it is still silent the handover stops and resumes later from the normal resume path.
- (void)startHandoffToPlayer:(AVPlayer *)player {
    [self cancelHandoff];
    if (player.volume > 0) player.volume = 0;
    SGExternalAudioSetStatus(@"AVPlayer: preparing external playback");
    double start = CMTimeGetSeconds(player.currentTime);
    [player play];
    __block double last = isfinite(start) ? start : 0;
    __block BOOL primed = NO;
    __block BOOL seeking = NO;
    __block int aligns = 0;
    // How long after asking for a seek the file's clock starts running again. A seek while
    // playing stalls on decoding the new position, so the seek's own completion time is not
    // the whole delay: without counting it, every retry lands the same way behind again.
    // The drift seen once the clock advances is exactly the prediction's error.
    __block double delayPrediction = 0.06;
    __block BOOL usedPrediction = NO;
    // the FLAC startup transient (the first buffer fill) and its seek stalls need
    // more room than an AAC item: six seconds before the handoff gives up
    __block CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 6.0;
    __weak typeof(self) weakSelf = self;
    NSTimer *timer = [NSTimer timerWithTimeInterval:0.01 repeats:YES block:^(NSTimer *t) {
        SGExternalCoordinator *strong = weakSelf;
        if (!strong || strong->_handoffTimer != t) {
            [t invalidate];
            return;
        }
        if (!strong->_takenOver || strong->_player != player) {
            [t invalidate];
            strong->_handoffTimer = nil;
            return;
        }
        SPTPlayerState *state = SGPlayerState();
        if (!state || state.isPaused || !state.isPlaying) return;
        if (CFAbsoluteTimeGetCurrent() > deadline) {
            [t invalidate];
            strong->_handoffTimer = nil;
            SGLog(@"external: the file did not start in time; Spotify continues");
            SGExternalAudioSetStatus(@"AVPlayer: start timed out; Spotify continues");
            strong->_gaveUp = YES;
            [strong endTakeoverQuick:NO];
            return;
        }
        // A scrub during the silent preroll just moves the target the loop chases; no separate
        // playing-file seek may run while the fade waits for alignment.
        if (strong->_forceSync) {
            strong->_forceSync = NO;
            [strong->_forceSyncTimer invalidate];
            strong->_forceSyncTimer = nil;
        }
        if (seeking || strong->_pendingSeek || strong->_seekInFlight || strong->_syncSeeking) return;
        double current = CMTimeGetSeconds(player.currentTime);
        if (!isfinite(current)) return;
        // Wait until the item's clock really advances: a play request takes a moment to start,
        // and lining up before then would leave the whole file behind Spotify's position.
        if (!primed) {
            if (current <= last + 0.001) return;
            primed = YES;
        }
        last = current;
        double live = [strong mirrorTarget];
        if (!isfinite(live)) return;
        double lead = [strong playLead];
        double drift = live + lead - current;
        if (usedPrediction) {
            usedPrediction = NO;
            delayPrediction = MIN(MAX(delayPrediction + drift, 0.005), 0.35);
        }
        if (fabs(drift) > kSGHandoffTolerance) {
            if (aligns < kSGHandoffAligns) {
                aligns++;
                double ceiling = strong->_fileDuration > 0 ? MAX(strong->_fileDuration - 0.3, 0) : INFINITY;
                // Aim where Spotify will be while the seek decodes and the clock starts again.
                double wanted = MIN(MAX(live + lead + delayPrediction, 0), ceiling);
                SGLog(@"external: silent handover drift %.0f ms, seeking to %.3f s (+%.0f ms)",
                    drift * 1000.0, wanted, delayPrediction * 1000.0);
                usedPrediction = YES;
                seeking = YES;
                CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
                [player seekToTime:CMTimeMakeWithSeconds(wanted, 600)
                    toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
                    completionHandler:^(BOOL finished) {
                        double elapsed = CFAbsoluteTimeGetCurrent() - started;
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (!strong || strong->_handoffTimer != t || strong->_player != player) return;
                            seeking = NO;
                            primed = NO;
                            double now = CMTimeGetSeconds(player.currentTime);
                            last = isfinite(now) ? now : 0;
                            SPTPlayerState *liveState = SGPlayerState();
                            if (liveState && liveState.isPlaying && !liveState.isPaused && player.rate == 0)
                                [player play];
                            deadline = CFAbsoluteTimeGetCurrent() + 1.2;
                            SGLog(@"external: silent handover seek %.0f ms (%@)", elapsed * 1000.0,
                                finished ? @"ok" : @"failed");
                        });
                    }];
                return;
            }
            if (fabs(drift) > 0.3) {
                // the aligns are spent and the file still runs a third of a second off:
                // FLAC seeks stall unpredictably, and chasing the residual longer has
                // not converged — hand the sound back rather than drift the song
                [t invalidate];
                strong->_handoffTimer = nil;
                SGLog(@"external: handover stayed %.0f ms off; Spotify continues", fabs(drift) * 1000.0);
                SGExternalAudioSetStatus(@"AVPlayer: could not line up; Spotify continues");
                strong->_gaveUp = YES;
                [strong endTakeoverQuick:NO];
                return;
            }
            // between the 12 ms window and the 0.3 s bound: crossfade in with the
            // residual — the takeover survives and the listener keeps the quality
            if (fabs(drift) > 0.03)
                SGLog(@"external: handover accepted at %.0f ms off", fabs(drift) * 1000.0);
        }
        [t invalidate];
        strong->_handoffTimer = nil;
        // The crossfade only works when the mod reaches Spotify's output: the gain is
        // how Spotify's copy goes quiet. zarz hands over within seconds of a song's
        // start, often before that output is wired — taking the sound anyway left both
        // copies playing. Wait for the output here; the handoff's own deadline hands
        // the sound back to Spotify if it never arrives.
        if (!SGPlayerPitchAvailable()) return;
        strong->_spotifyLowered = YES;
        [strong reportActivePlaybackSuccess];
        SGExternalAudioSetStatus(@"AVPlayer: started external playback");
        SGLog(@"external: handover lined up at %.0f ms drift", drift * 1000.0);
        [strong fadeSpotifyGainTo:0 duration:kSGHandoffCrossfade];
        [strong fadePlayer:player to:1 duration:kSGHandoffCrossfade done:nil];
    }];
    _handoffTimer = timer;
    [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
}

- (void)stopPCMSource {
    if (_pcmMode || SGExternalPCMActive()) {
        SGExternalPCMStop();
        SGLog(@"external: PCM source stopped");
    }
    _pcmMode = NO;
    _pcmRate = 0;
}

// The file's chain position for a reported Spotify position. The chain path does not
// carry AVPlayer's FLAC pipeline skew, so FLAC uses the same modest lead as every format.
- (double)pcmTargetForPosition:(double)position {
    if (!isfinite(position)) return NAN;
    double ceiling = _fileDuration > 0 ? MAX(_fileDuration - 0.3, 0) : INFINITY;
    return MIN(MAX(position + kSGPlayLead, 0), ceiling);
}

// Moves the PCM source to a track position (seek, repeat/restart, or inferred jump).
- (void)seekPCMToTrackPosition:(double)position {
    if (!_pcmMode || !isfinite(position)) return;
    double target = [self pcmTargetForPosition:position];
    if (!isfinite(target)) return;
    SGExternalPCMSeekTo(target);
    _pcmSeekGuardUntil = CFAbsoluteTimeGetCurrent() + 0.5;
    _pcmHavePosition = NO;
    _pcmDriftStrikes = 0;
    SGLog(@"external: PCM seek to %.2f s", target);
}

// A file the PCM decoder could not finish is replaced like an AVPlayer item failure: drop
// the cache entry, cool its source down, and ask again for another source up to twice.
- (void)pcmSourceFailed:(NSString *)reason {
    if (!_takenOver || !_pcmMode) return;
    NSString *source = [self activeSource];
    [self reportSourceFailureForActiveEntry];
    [self discardCurrentCacheEntry];
    SGLog(@"external: PCM source failed (%@); asking for another source", reason ?: @"?");
    SGExternalAudioSetStatus([NSString stringWithFormat:@"External: %@", reason ?: @"audio failed"]);
    _gaveUp = YES;
    [self endTakeover];
    if (![self retryCurrentSongWithoutSource:source])
        SGLog(@"external: the failed file was not replaced; Spotify continues");
}

// Associates each report with a running baseline so an uncommanded jump (a remote seek, a
// repeat wrap) seeks the PCM source too. Explicit seek commands are handled separately.
- (void)observePCMPosition:(double)position state:(SPTPlayerState *)state {
    if (!_pcmMode || !isfinite(position)) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    double speed = state.playbackSpeed;
    if (!isfinite(speed) || speed <= 0) speed = 1;
    BOOL paused = state.isPaused || !state.isPlaying;
    if (now >= _pcmSeekGuardUntil && _pcmHavePosition && !_forceSync && !_handoffTimer) {
        double expected = _pcmLastPaused ? _pcmLastPosition
            : _pcmLastPosition + (now - _pcmLastReportAt) * _pcmLastSpeed;
        double jump = position - expected;
        if (fabs(jump) > 1.0) {
            SGLog(@"external: PCM follows a reported jump of %+.2f s to %.2f s", jump, position);
            [self seekPCMToTrackPosition:position];
        }
    }
    _pcmLastPosition = position;
    _pcmLastReportAt = now;
    _pcmLastPaused = paused;
    _pcmLastSpeed = speed;
    _pcmHavePosition = YES;
}

// Keeps the PCM source alive across an output route change (its rate changed, or the
// output was rebuilt): without it the selector would stop matching and the hidden
// AVPlayer would leave the listener with Spotify's own sound or silence.
- (void)ensurePCMSource {
    if (!_pcmMode || _handoffTimer || !_takeoverFile) return;
    if (SGExternalPCMFailed()) {
        [self pcmSourceFailed:@"the decoder failed"];
        return;
    }
    if (SGExternalPCMEndedEarly()) {
        [self pcmSourceFailed:@"the file ended early"];
        return;
    }
    if (SGExternalPCMActive() && _fileDuration > 0) {
        SPTPlayerState *endState = SGPlayerState();
        double played = SGExternalPCMPosition();
        BOOL advancing = endState && endState.isPlaying && !endState.isPaused;
        if (advancing && isfinite(played) && played >= _fileDuration - 0.05) {
            double trackDuration = endState.duration;
            SGLog(@"external: PCM source ended at %.1f s (track %.1f s); Spotify finishes",
                _fileDuration, trackDuration);
            SGExternalAudioSetStatus(@"External: chain playback finished");
            _gaveUp = YES;
            [self endTakeover];
            return;
        }
    }
    if (!SGPlayerSpeedAllowed()) return;
    AudioStreamBasicDescription format = {0};
    if (!SGPlayerMusicClientFormat(&format)) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (SGExternalPCMActive() && fabs(format.mSampleRate - _pcmRate) <= 0.5) {
        // A large persistent offset is corrected by seeking the file; Sing's read-ahead
        // makes the rendered file position lead the reported clock, so that case is left
        // to the ring and the seek paths.
        SPTPlayerState *live = SGPlayerState();
        double reported = [self mirrorTarget];
        double rendered = SGExternalPCMPosition();
        // The selector is pulled ahead by Sing's held lead even after the mic/stage stops
        // changing the sound; that buffered audio is not drift and must not seek the file back.
        double expected = [self pcmTargetForPosition:reported] + SGSingHeldLead();
        if (live && live.isPlaying && !live.isPaused && !SGSingChangesSound()
            && now >= _pcmSeekGuardUntil && isfinite(rendered) && isfinite(expected)) {
            double drift = rendered - expected;
            if (fabs(drift) > 0.4) {
                if (++_pcmDriftStrikes >= 2) {
                    SGLog(@"external: PCM source drifted %+.0f ms (%.2f s vs %.2f s); re-aligning",
                        drift * 1000.0, rendered, expected);
                    [self seekPCMToTrackPosition:reported];
                }
            } else {
                _pcmDriftStrikes = 0;
            }
        } else {
            _pcmDriftStrikes = 0;
        }
        return;
    }
    if (now < _pcmRetryAt) return;
    _pcmRetryAt = now + 1.0;
    double position = [self mirrorTarget];
    double target = [self pcmTargetForPosition:position];
    if (!isfinite(target)) return;
    SGLog(@"external: PCM output changed (%.0f Hz -> %.0f Hz); restarting at %.2f s",
        _pcmRate, format.mSampleRate, target);
    SGExternalPCMStop();
    NSString *error = nil;
    if (SGExternalPCMStart(_takeoverFile, target, format.mSampleRate, _fileDuration,
                           self->_spotifyGain, &error)) {
        _pcmRate = format.mSampleRate;
        _pcmRetryAt = 0;
        _pcmSeekGuardUntil = CFAbsoluteTimeGetCurrent() + 0.5;
        _pcmHavePosition = NO;
        _pcmDriftStrikes = 0;
    } else {
        SGLog(@"external: PCM restart failed (%@); Spotify plays until it recovers", error ?: @"?");
    }
}

// Waits for Spotify's output to be wired into the chain, then replaces the mixer source
// with the external file. The hidden AVPlayer keeps its old role as a duration/end marker
// only; its volume stays zero so nothing is heard twice.
- (void)startPCMHandoffToPlayer:(AVPlayer *)player {
    [self cancelHandoff];
    player.volume = 0;
    SGExternalAudioSetStatus(@"External: preparing chain playback");
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + 6.0;
    __weak typeof(self) weakSelf = self;
    _handoffTimer = [NSTimer timerWithTimeInterval:0.04 repeats:YES block:^(NSTimer *timer) {
        SGExternalCoordinator *strong = weakSelf;
        if (!strong || strong->_handoffTimer != timer) {
            [timer invalidate];
            return;
        }
        if (!strong->_takenOver || strong->_player != player) {
            [timer invalidate];
            strong->_handoffTimer = nil;
            return;
        }
        if (CFAbsoluteTimeGetCurrent() > deadline) {
            [timer invalidate];
            strong->_handoffTimer = nil;
            SPTPlayerState *nowState = SGPlayerState();
            BOOL modified = SGSingChangesSound();
            double nowSpeed = nowState ? nowState.playbackSpeed : 1;
            if (isfinite(nowSpeed) && fabs(nowSpeed) > 0.001 && fabs(nowSpeed - 1) > 0.001)
                modified = YES;
            if (!modified && nowState && nowState.isPlaying && !nowState.isPaused) {
                SGLog(@"external: PCM output never became reachable; using the AVPlayer fallback");
                strong->_pcmCapable = NO;
                [strong startHandoffToPlayer:player];
                return;
            }
            SGLog(@"external: PCM output never became reachable; Spotify continues");
            SGExternalAudioSetStatus(@"External: output not reachable; Spotify continues");
            strong->_gaveUp = YES;
            [strong endTakeoverQuick:NO];
            return;
        }
        if (!SGPlayerSpeedAllowed() || !SGPlayerPitchAvailable()) return;
        SPTPlayerState *state = SGPlayerState();
        if (!state || state.isPaused || !state.isPlaying) return;
        AudioStreamBasicDescription format = {0};
        if (!SGPlayerMusicClientFormat(&format) || format.mFormatID != kAudioFormatLinearPCM
            || format.mChannelsPerFrame != 2 || format.mBitsPerChannel != 32
            || !isfinite(format.mSampleRate)) return;
        double pos = [strong mirrorTarget];
        if (!isfinite(pos)) return;
        double target = [strong pcmTargetForPosition:pos];
        if (!isfinite(target)) return;
        NSString *error = nil;
        if (!SGExternalPCMStart(strong->_takeoverFile, target, format.mSampleRate,
                                strong->_fileDuration, strong->_spotifyGain, &error)) {
            [timer invalidate];
            strong->_handoffTimer = nil;
            BOOL modified = SGSingChangesSound();
            double speed = state.playbackSpeed;
            if (isfinite(speed) && fabs(speed) > 0.001 && fabs(speed - 1) > 0.001) modified = YES;
            if (!modified) {
                SGLog(@"external: PCM source could not start (%@); using the AVPlayer fallback",
                    error ?: @"?");
                strong->_pcmCapable = NO;
                [strong startHandoffToPlayer:player];
                return;
            }
            SGLog(@"external: PCM source could not start (%@); Spotify continues", error ?: @"?");
            SGExternalAudioSetStatus(@"External: chain playback unavailable");
            strong->_gaveUp = YES;
            [strong endTakeoverQuick:NO];
            return;
        }
        [timer invalidate];
        strong->_handoffTimer = nil;
        strong->_pcmMode = YES;
        strong->_pcmRate = format.mSampleRate;
        strong->_spotifyLowered = NO;
        strong->_pcmSeekGuardUntil = CFAbsoluteTimeGetCurrent() + 0.5;
        strong->_pcmHavePosition = NO;
        strong->_pcmDriftStrikes = 0;
        [strong reportActivePlaybackSuccess];
        if (strong->_spotifyGain != 1.0f) [strong fadeSpotifyGainTo:1 duration:kSGHandoffFade];
        player.volume = 0;
        if (player.rate == 0) [player play];
        SGExternalAudioSetStatus(@"External: chain playback started");
        SGLog(@"external: PCM handoff at %.2f s (%.0f Hz); Sing, speed and effects see the file",
            target, format.mSampleRate);
    }];
    [NSRunLoop.mainRunLoop addTimer:_handoffTimer forMode:NSRunLoopCommonModes];
}

- (void)playTakenOverPlayer:(AVPlayer *)player {
    if (!_takenOver || _player != player) return;
    if (_pcmMode) {
        [self cancelHandoff];
        player.volume = 0;
        // Keep AVPlayer playing at volume 0 so the Dolby Atmos indicator keeps showing.
        if (!SGExternalPCMActive() && _pcmCapable) {
            [self startPCMHandoffToPlayer:player];
            return;
        }
        double position = [self mirrorTarget];
        if (isfinite(position) && SGExternalPCMActive()) {
            [self seekPCMToTrackPosition:position];
            if (player.rate == 0) [player play];
        }
        player.volume = 0;
        SGExternalAudioSetStatus(@"External: chain playback started");
        return;
    }
    if (_pcmCapable) {
        [self startPCMHandoffToPlayer:player];
        return;
    }
    if (!_spotifyLowered) {
        [self startHandoffToPlayer:player];
        return;
    }
    [self cancelHandoff];
    [player play];
    SGExternalAudioSetStatus(@"AVPlayer: started external playback");
    [self fadePlayer:player to:1 duration:kSGHandoffFade done:nil];
}

// Seek the paused item until its position matches Spotify's live one; each round takes only
// a few milliseconds because the item is local and the seek tolerance is zero.
- (void)positionReadyItem:(AVPlayer *)player attempts:(int)attempts completion:(void (^)(BOOL ok))completion {
    double target = [self mirrorTarget];
    double current = CMTimeGetSeconds(player.currentTime);
    if (!isfinite(target)) target = isfinite(current) ? current : 0;
    double ceiling = _fileDuration > 0 ? MAX(_fileDuration - 0.3, 0) : INFINITY;
    if (_pcmCapable) target = [self pcmTargetForPosition:target];
    else target = MIN(MAX(target + [self playLead], 0), ceiling);
    if (isfinite(current) && fabs(target - current) <= kSGSyncReadyTolerance) {
        completion(YES);
        return;
    }
    if (attempts >= 3) {
        completion(YES);
        return;
    }
    [player seekToTime:CMTimeMakeWithSeconds(target, 600)
        toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
        completionHandler:^(BOOL finished) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!self->_takenOver || self->_player != player) return;
                if (!finished) { completion(NO); return; }
                [self positionReadyItem:player attempts:attempts + 1 completion:completion];
            });
        }];
}

- (void)seekPausedPlayerToTarget {
    if (!_takenOver || !_player || _pendingSeek || _seekInFlight || _syncSeeking) return;
    double reported = [self mirrorTarget];
    double current = CMTimeGetSeconds(_player.currentTime);
    if (!isfinite(reported) || !isfinite(current)) return;
    if (_fileDuration <= 0) {
        double duration = CMTimeGetSeconds(_player.currentItem.duration);
        if (isfinite(duration) && duration > 0) _fileDuration = duration;
    }
    if (_pcmMode) {
        [self seekPCMToTrackPosition:reported];
        return;
    }
    double ceiling = _fileDuration > 0 ? MAX(_fileDuration - 0.3, 0) : INFINITY;
    double target = MIN(MAX(reported + [self playLead], 0), ceiling);
    if (fabs(target - current) <= kSGSyncForcedTolerance) return;
    _syncSeeking = YES;
    AVPlayer *player = _player;
    [player seekToTime:CMTimeMakeWithSeconds(target, 600)
        toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
        completionHandler:^(BOOL finished) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!self->_takenOver || self->_player != player) return;
                self->_syncSeeking = NO;
            });
        }];
}

// Keep the file at Spotify's live position. The file always plays at its native rate: rate
// trims colour the sound and repeated seeks interrupt it. Small offsets are left alone (the
// handoff and resume realign while silent); a large, persistent offset is sought, with the
// measured seek delay folded in. A position that is not advancing normally is ignored so a
// loading/buffering clock cannot drive the mirror.
- (void)syncTakenOverPlayerForce:(BOOL)force {
    [self syncTakenOverPlayerForce:force attempts:0];
}

// The seek's stall prediction is just a prediction — a FLAC seek's frame scan varies — so the
// alignment re-measures after each seek and closes the remainder within a couple of rounds
// instead of leaving it in the mirror's dead zone for the rest of the song.
- (void)syncTakenOverPlayerForce:(BOOL)force attempts:(int)attempts {
    if (!_takenOver || !_player) return;
    if (_pcmMode) {
        if (force) _forceSync = NO;
        return;
    }
    if (_handoffTimer) {
        if (force) _forceSync = NO;
        return;
    }
    if (_pendingSeek || _seekInFlight || _syncSeeking) {
        if (force) {
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                dispatch_get_main_queue(), ^{
                    SGExternalCoordinator *strong = weakSelf;
                    if (strong && strong->_takenOver && strong->_forceSync)
                        [strong syncTakenOverPlayerForce:YES];
                });
        }
        return;
    }
    if (!force && (_fadeTimer || _forceSync)) return;
    SPTPlayerState *state = SGPlayerState();
    if (!state) {
        if (force) _forceSync = NO;
        return;
    }
    NSString *uri = SGURIString(state.track.URI);
    if (state.isPaused || !state.isPlaying || !_uri.length || ![uri isEqualToString:_uri]) {
        if (force) _forceSync = NO;
        return;
    }
    if (_player.rate == 0) {
        if (force) _forceSync = NO;
        return;
    }
    double target = [self mirrorTarget];
    double current = CMTimeGetSeconds(_player.currentTime);
    if (!isfinite(target) || !isfinite(current)) {
        if (force) _forceSync = NO;
        return;
    }
    target += [self playLead];
    if (_fileDuration <= 0) {
        double duration = CMTimeGetSeconds(_player.currentItem.duration);
        if (isfinite(duration) && duration > 0) _fileDuration = duration;
    }
    if (_fileDuration > 0 && current > _fileDuration - 0.3) {
        // judged on the file's own clock: a mis-estimated duration must not cut playback short
        SGExternalAudioSetStatus([NSString stringWithFormat:
            @"AVPlayer: file ended at %.1f s; Spotify resumed", _fileDuration]);
        double trackDuration = state.duration > 0 ? state.duration : 0;
        SGLog(@"external: the file ended at %.1f s (track %.1f s, flac %d); Spotify finishes",
            _fileDuration, trackDuration, _fileIsFlac);
        _gaveUp = YES;
        [self endTakeover];
        return;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!force) {
        if (_syncSampleAt > 0) {
            double dt = now - _syncSampleAt;
            double advance = target - _syncSampleTarget;
            // While playing, Spotify's clock should run on at about wall speed. A frozen or
            // jumping clock is a loading/buffering report, not a position to seek the file to.
            if (dt > 0.02 && (advance < dt * 0.15 || advance > dt * 2.5 + 0.5)) {
                _syncSampleAt = now;
                _syncSampleTarget = target;
                _syncStrikes = 0;
                return;
            }
        }
        _syncSampleAt = now;
        _syncSampleTarget = target;
    } else {
        _syncSampleAt = 0;
        _syncStrikes = 0;
    }
    double drift = target - current;
    if (force) {
        if (fabs(drift) <= kSGSyncForcedTolerance) {
            _syncStrikes = 0;
            _syncCorrectionStreak = 0;
            _forceSync = NO;
            return;
        }
    } else if (fabs(drift) < kSGSyncSeekThreshold) {
        _syncStrikes = 0;
        return;
    } else {
        if (now < _syncCooldownUntil) return;
        _syncStrikes++;
        if (_syncStrikes < 2) return;
        if (now - _lastSyncCorrectionAt < 1.5) _syncCorrectionStreak++;
        else _syncCorrectionStreak = 0;
        _lastSyncCorrectionAt = now;
        _syncCooldownUntil = now + MIN(2.0, 0.45 * (1 << MIN(_syncCorrectionStreak, 2)));
        _syncStrikes = 0;
    }
    if (force) _forceSync = NO;
    double ceiling = _fileDuration > 0 ? MAX(_fileDuration - 0.3, 0) : INFINITY;
    // A correction seek stalls for about _seekLead while it decodes, so a retry aims
    // past that or every round lands the same distance behind the target. The first
    // seek after a scrub aims plain: Spotify's reported position holds at the
    // destination until its transport resumes, so there is nothing to outrun yet.
    double stall = attempts > 0 ? _seekLead : 0;
    double wanted = MIN(MAX(target + stall, 0), ceiling);
    _lastScrubFresh = target - [self playLead];
    SGLog(@"external: forced seek: drift %+.0f ms, target %.2f s (stall %.0f ms, flac %d)",
        (current - target) * 1000.0, wanted, stall * 1000.0, _fileIsFlac);
    _syncSeeking = YES;
    AVPlayer *player = _player;
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    [player seekToTime:CMTimeMakeWithSeconds(wanted, 600)
        toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
        completionHandler:^(BOOL finished) {
            double elapsed = CFAbsoluteTimeGetCurrent() - started;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!self->_takenOver || self->_player != player) return;
                self->_syncSeeking = NO;
                if (!finished) return;
                if (elapsed >= 0 && elapsed < 0.8) {
                    double measured = MIN(MAX(elapsed, 0), 0.5);
                    self->_seekLead = MIN(MAX(0.6 * self->_seekLead + 0.4 * measured, 0), 0.5);
                }
                // verify the landing: close the prediction's remainder now, while the seek's
                // own stall is still folded into the lead
                double fresh = [self mirrorTarget];
                double current = CMTimeGetSeconds(player.currentTime);
                if (isfinite(fresh) && isfinite(current)) {
                    double remaining = fresh + [self playLead] - current;
                    SGLog(@"external: scrub landing %d: %+.0f ms (clock %.2f, target %.2f)",
                        attempts, remaining * 1000.0, current, fresh);
                    _lastScrubFresh = fresh;
                    if (fabs(remaining) > 0.03 && attempts < 3) {
                        [self syncTakenOverPlayerForce:YES attempts:attempts + 1];
                    }
                }
            });
        }];
}

// Spotify's reports can flicker paused/playing while a track loads or a stream rebuffers.
// Wait for a short stable stretch and verify the live state before moving the file's transport,
// so a transient report cannot turn external playback into rapid pauses and resumes.
- (void)scheduleTransportPaused:(BOOL)paused {
    if (!_takenOver || !_player) return;
    if (_pendingSeek) {
        _pendingPlay = !paused;
        return;
    }
    if (_transportScheduled && _transportPaused == paused) return;
    [_transportTimer invalidate];
    _transportScheduled = YES;
    _transportPaused = paused;
    NSUInteger generation = ++_transportGeneration;
    __weak typeof(self) weakSelf = self;
    // a short settle so a single flickering report cannot flap the transport, short enough
    // that play and pause answer like Spotify's own transport
    _transportTimer = [NSTimer timerWithTimeInterval:0.04 repeats:NO block:^(NSTimer *timer) {
        SGExternalCoordinator *strong = weakSelf;
        if (!strong) return;
        if (strong->_transportGeneration != generation) return;
        strong->_transportTimer = nil;
        strong->_transportScheduled = NO;
        [strong applyTransportPaused:paused];
    }];
    [NSRunLoop.mainRunLoop addTimer:_transportTimer forMode:NSRunLoopCommonModes];
}

// A paused file stays exactly where it was while Spotify's paused clock is frozen. On resume
// it is realigned while silent, before the first audible buffer, so the pause never leaves a
// lasting offset or needs a correction seek during playback.
- (void)alignPausedPlayerAndResume:(AVPlayer *)player generation:(NSUInteger)playbackGeneration {
    if (!_takenOver || _player != player || _playbackGeneration != playbackGeneration) return;
    SPTPlayerState *live = SGPlayerState();
    if (!live || live.isPaused || !live.isPlaying) return;
    if (_pendingSeek || _seekInFlight || _syncSeeking) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
                SGExternalCoordinator *strong = weakSelf;
                if (strong) [strong alignPausedPlayerAndResume:player
                    generation:playbackGeneration];
            });
        return;
    }
    if (_pcmMode) {
        [self playTakenOverPlayer:player];
        return;
    }
    [self positionReadyItem:player attempts:0 completion:^(BOOL ok) {
        if (!self->_takenOver || self->_player != player
            || self->_playbackGeneration != playbackGeneration) return;
        SPTPlayerState *now = SGPlayerState();
        if (!now || now.isPaused || !now.isPlaying) return;
        [self playTakenOverPlayer:player];
    }];
}

- (void)applyTransportPaused:(BOOL)paused {
    if (!_takenOver || !_player || _pendingSeek) return;
    SPTPlayerState *live = SGPlayerState();
    if (!live) return;
    NSString *uri = SGURIString(live.track.URI);
    if (!uri.length || ![uri isEqualToString:_uri]) return;
    if (_pcmMode) {
        if (!paused && _handoffTimer) return;
        [self cancelHandoff];
        AVPlayer *player = _player;
        player.volume = 0;
        if (paused) {
            if (player.rate != 0) [player pause];
            _playbackGeneration++;
            if (_forceSync) {
                _forceSync = NO;
                [_forceSyncTimer invalidate];
                _forceSyncTimer = nil;
                [self seekPausedPlayerToTarget];
            }
        } else {
            BOOL needSync = NO;
            if (_forceSync) {
                _forceSync = NO;
                [_forceSyncTimer invalidate];
                _forceSyncTimer = nil;
                needSync = YES;
            }
            if (!SGExternalPCMActive() && _pcmCapable) {
                [self playTakenOverPlayer:player];
                return;
            }
            if (needSync) {
                double position = [self mirrorTarget];
                if (isfinite(position) && SGExternalPCMActive())
                    [self seekPCMToTrackPosition:position];
            }
            player.volume = 0;
            if (player.rate != 0) [player pause];
            SGExternalAudioSetStatus(@"External: chain playback started");
        }
        return;
    }
    if (paused) {
        if (!live.isPaused) return;
        [self cancelHandoff];
        if (_player.rate != 0 && !(_fadeTimer && _fadeTarget == 0)) {
            AVPlayer *player = _player;
            NSUInteger playbackGeneration = ++_playbackGeneration;
            [self fadePlayer:player to:0 duration:kSGPauseFade done:^{
                if (self->_playbackGeneration == playbackGeneration
                    && self->_takenOver && self->_player == player)
                    [player pause];
            }];
        } else if (_player.rate == 0) {
            _playbackGeneration++;
        }
        if (_forceSync) {
            _forceSync = NO;
            [_forceSyncTimer invalidate];
            _forceSyncTimer = nil;
            [self seekPausedPlayerToTarget];
        }
    } else {
        if (live.isPaused || !live.isPlaying) return;
        if (_handoffTimer) return;
        if (_player.rate == 0 || (_fadeTimer && _fadeTarget == 0)) {
            NSUInteger playbackGeneration = ++_playbackGeneration;
            _syncSampleAt = 0;
            _syncStrikes = 0;
            AVPlayer *player = _player;
            if (_fadeTimer) {
                [_fadeTimer invalidate];
                _fadeTimer = nil;
                _fadeDone = nil;
                _fadeTarget = 0;
            }
            player.volume = 0;
            if (player.rate != 0) [player pause];
            [self alignPausedPlayerAndResume:player generation:playbackGeneration];
        }
    }
}

- (void)scheduleForceSyncCheck {
    [_forceSyncTimer invalidate];
    __weak typeof(self) weakSelf = self;
    _forceSyncTimer = [NSTimer timerWithTimeInterval:0.1 repeats:NO block:^(NSTimer *timer) {
        SGExternalCoordinator *strong = weakSelf;
        if (!strong) return;
        strong->_forceSyncTimer = nil;
        [strong performForcedSeek];
    }];
    [NSRunLoop.mainRunLoop addTimer:_forceSyncTimer forMode:NSRunLoopCommonModes];
}

- (void)performForcedSeek {
    if (!_takenOver || !_player || !_forceSync) return;
    SPTPlayerState *live = SGPlayerState();
    if (!live) {
        _forceSync = NO;
        return;
    }
    NSString *uri = SGURIString(live.track.URI);
    if (!uri.length || ![uri isEqualToString:_uri]) {
        _forceSync = NO;
        return;
    }
    if (live.isPaused) {
        _forceSync = NO;
        [self seekPausedPlayerToTarget];
        return;
    }
    if (!live.isPlaying) {
        _forceSync = NO;
        return;
    }
    // Wait briefly for the report carrying the seek's result, coalescing a scrub burst into
    // one correction at the final position. After a fallback deadline use the newest state.
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (SGPlayerPublicationSerial() == _seekCommandSerial && now - _seekCommandAt < 0.35) {
        [self scheduleForceSyncCheck];
        return;
    }
    if (now - _lastForcedSeekAt < 0.25) {
        [self scheduleForceSyncCheck];
        return;
    }
    _lastForcedSeekAt = now;
    if (_pcmMode) {
        AVPlayer *pcmPlayer = _player;
        pcmPlayer.volume = 0;
        // Keep AVPlayer playing at volume 0 so the Dolby Atmos indicator keeps showing.
        SPTPlayerState *pcmState = SGPlayerState();
        double target = [self mirrorTarget];
        if (pcmState && isfinite(target) && (pcmState.isPlaying || pcmState.isPaused))
            [self seekPCMToTrackPosition:target];
        _forceSync = NO;
        return;
    }
    [self scrubRealign];
}

// A scrub while the file is audible never lands cleanly: the pipeline flush drains the old
// content and the clock and the ear disagree from then on. So a scrub follows the same route
// as the handover that already works — duck the file, seek while silent (sample-exact, the
// mirror verified), then bring it back — trading a moment of silence for a lasting offset.
- (void)scrubRealign {
    if (!_takenOver || !_player) return;
    _forceSync = NO;
    [_forceSyncTimer invalidate];
    _forceSyncTimer = nil;
    AVPlayer *player = _player;
    NSUInteger playbackGeneration = ++_playbackGeneration;
    [self cancelHandoff];
    if (player.rate != 0) {
        [self fadePlayer:player to:0 duration:kSGPauseFade done:^{
            if (self->_playbackGeneration != playbackGeneration || !self->_takenOver
                || self->_player != player) return;
            [player pause];
            self->_syncSampleAt = 0;
            self->_syncStrikes = 0;
            [self alignPausedPlayerAndResume:player generation:playbackGeneration];
        }];
    } else {
        self->_syncSampleAt = 0;
        self->_syncStrikes = 0;
        [self alignPausedPlayerAndResume:player generation:playbackGeneration];
    }
}

// A file AVPlayer refused (corrupt, unreadable, wrong container): drop the cache entry
// and ask again without the source that handed it over, before returning to Spotify.
- (void)playbackFileFailed:(NSError *)failure {
    NSError *underlying = failure.userInfo[NSUnderlyingErrorKey];
    NSString *extra = underlying
        ? [NSString stringWithFormat:@", underlying %@ %ld", underlying.domain ?: @"?",
            (long)underlying.code]
        : @"";
    SGExternalAudioSetStatus([NSString stringWithFormat:@"AVPlayer: item failed (%@)",
        failure.localizedDescription ?: @"?"]);
    SGLog(@"external: the file failed (%@, %@ %ld%@, %@); Spotify resumes",
        failure.localizedDescription ?: @"?", failure.domain ?: @"?", (long)failure.code,
        extra, failure.localizedFailureReason ?: @"-");
    NSString *source = [self activeSource];
    [self reportSourceFailureForActiveEntry];
    [self discardCurrentCacheEntry];
    _gaveUp = YES;
    [self endTakeover];
    [self retryCurrentSongWithoutSource:source];
}

// A file that actually reached the listener clears its source's cooldown and is the one
// a replay tries first. Reported once per entry, after the handover really happened.
- (void)reportActivePlaybackSuccess {
    if (_successReported) return;
    NSDictionary *entry = _activeCacheKey.length ? _sessionCache[_activeCacheKey] : nil;
    NSString *playedSource = entry[@"source"];
    if (!playedSource.length) return;
    _successReported = YES;
    SGExternalChainReportSuccess(playedSource);
    SGExternalRememberRun(_uri, playedSource, entry[@"quality"] ?: @"");
}

// The source of the active cache entry just produced a bad file; let the chain cool it
// down behind the other source for the next songs.
- (void)reportSourceFailureForActiveEntry {
    NSString *source = nil;
    if (_activeCacheKey.length) {
        NSDictionary *entry = _sessionCache[_activeCacheKey];
        if ([entry[@"source"] isKindOfClass:NSString.class]) source = entry[@"source"];
    }
    if (!source.length) source = [self activeSource];
    if (source.length) SGExternalChainReportFailure(source);
}

// Which source produced the active entry: the key starts with its name.
- (NSString *)activeSource {
    if (!_activeCacheKey.length) return nil;
    NSArray<NSString *> *parts = [_activeCacheKey componentsSeparatedByString:@"|"];
    return parts.count ? parts.firstObject : nil;
}

// The current file is unusable (failed or too short): ask again without the source it
// came from, up to twice, before letting Spotify keep the song.
- (BOOL)retryCurrentSongWithoutSource:(NSString *)source {
    if (_playbackFailures >= 2) return NO;
    SPTPlayerState *state = SGPlayerState();
    if (!state || state.isPaused || !state.isPlaying) return NO;
    if (![SGURIString(state.track.URI) isEqualToString:_uri]) return NO;
    if (!SGHidden(SGKeyExternalAudio)) return NO;
    if (SGFlag(SGKeyLossless, NO)) return NO;
    _playbackFailures++;
    _excludedSource = source.length ? [source copy] : nil;
    _gaveUp = NO;
    SGExternalAudioSetStatus([NSString stringWithFormat:
        @"External: retrying without %@", source ?: @"the failed source"]);
    SGLog(@"external: retrying the song without %@ (attempt %ld)",
        source ?: @"?", (long)_playbackFailures);
    [self fetchAndTakeOver:state attempt:(int)_playbackFailures];
    return YES;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if (context != kItemStatusContext) return;
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        });
        return;
    }
    if (!_player || object != _player.currentItem) return;
    if (_player.currentItem.status == AVPlayerItemStatusFailed) {
        [self playbackFileFailed:_player.currentItem.error];
        return;
    }
    if (_player.currentItem.status != AVPlayerItemStatusReadyToPlay
        || !_pendingSeek || _seekInFlight) return;
    // at creation the duration is still NaN; only now does the item know its length
    _fileDuration = CMTimeGetSeconds(_player.currentItem.duration);
    if (!isfinite(_fileDuration) || _fileDuration <= 0) _fileDuration = 0;
    AVPlayer *player = _player;
    // A file whose own length is well short of the Spotify track is a different master
    // (or a truncated transcript): reject it before it plays, and ask the other source.
    SPTPlayerState *lengthState = SGPlayerState();
    double expectedSeconds = lengthState && lengthState.duration > 0 ? lengthState.duration : 0;
    if (expectedSeconds > 5.0 && _fileDuration > 0
        && _fileDuration < expectedSeconds - 2.5) {
        SGLog(@"external: the file is %.1f s for a %.1f s track; asking for another source",
            _fileDuration, expectedSeconds);
        SGExternalAudioSetStatus([NSString stringWithFormat:
            @"AVPlayer: file too short (%.1f s of %.1f s)", _fileDuration, expectedSeconds]);
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            SGExternalCoordinator *strong = weakSelf;
            if (!strong || !strong->_takenOver || !strong->_pendingSeek
                || strong->_player != player) return;
            NSString *source = [strong activeSource];
            [strong reportSourceFailureForActiveEntry];
            [strong discardCurrentCacheEntry];
            strong->_gaveUp = YES;
            [strong endTakeover];
            if (![strong retryCurrentSongWithoutSource:source])
                SGLog(@"external: the short file was not replaced; Spotify continues");
        });
        return;
    }
    // The chain path needs a stereo file ExtAudioFile can decode at Spotify's client
    // rate; otherwise the old muted-Spotify AVPlayer handoff stays the fallback.
    NSString *pcmReason = nil;
    _pcmCapable = _takeoverFile ? SGExternalPCMCanPlay(_takeoverFile, &pcmReason) : NO;
    double readySpeed = lengthState ? lengthState.playbackSpeed : 1;
    BOOL readySpeedChanged = isfinite(readySpeed) && fabs(readySpeed) > 0.001
        && fabs(readySpeed - 1) > 0.001;
    BOOL readySingChanged = SGSingChangesSound();
    if ((readySpeedChanged || readySingChanged) && !_pcmCapable) {
        SGLog(@"external: %@ changed the sound and the file is not PCM-chain capable (%@); Spotify continues",
            readySpeedChanged ? @"speed" : @"Sing", pcmReason ?: @"?");
        SGExternalAudioSetStatus(readySpeedChanged
            ? @"External audio: disabled while playback speed is changed"
            : @"External audio: disabled while Sing changes audio");
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            SGExternalCoordinator *strong = weakSelf;
            if (!strong || !strong->_takenOver || strong->_player != player) return;
            strong->_gaveUp = YES;
            [strong endTakeover];
        });
        return;
    }
    if (!_pcmCapable)
        SGLog(@"external: PCM chain unsupported (%@); using the AVPlayer fallback", pcmReason ?: @"?");
    _seekInFlight = YES;
    [self positionReadyItem:player attempts:0 completion:^(BOOL ok) {
        if (!self->_takenOver || self->_player != player) return;
        self->_seekInFlight = NO;
        self->_pendingSeek = NO;
        if (!ok) {
            SGExternalAudioSetStatus(@"AVPlayer: initial seek failed");
            SGLog(@"external: the initial seek failed; Spotify resumes");
            [self discardCurrentCacheEntry];
            self->_gaveUp = YES;
            [self endTakeover];
            return;
        }
        self->_forceSync = NO;
        SGAudioQualitySetExternalTier(self->_takeoverTier);
        // The chain handover is yet to happen; report clean only once it does (or the
        // old AVPlayer path starts).
        if (!self->_pcmCapable) [self reportActivePlaybackSuccess];
        double trackSeconds = 0;
        SPTPlayerState *readyState = SGPlayerState();
        if (readyState && readyState.duration > 0) trackSeconds = readyState.duration;
        SGExternalAudioSetStatus([NSString stringWithFormat:
            @"External: ready (track %.1f s, %@%@, lead %+.2f); seek completed",
            trackSeconds,
            self->_fileIsFlac ? @"flac" : @"mp4",
            self->_flacRate
                ? [NSString stringWithFormat:@" %ld Hz, file %.1f s",
                    (long)self->_flacRate, self->_flacSeconds]
                : @"",
            [self playLead]]);
        if (self->_pendingPlay) [self playTakenOverPlayer:player];
        else {
            player.volume = 0;
            self->_playbackGeneration++;
        }
    }];
}

- (void)seekCommand {
    if (!_takenOver) return;
    _forceSync = YES;
    _seekCommandSerial = SGPlayerPublicationSerial();
    _seekCommandAt = CFAbsoluteTimeGetCurrent();
    // Coalesce a scrub burst: seek once the commands settle, using the final reported position.
    [self scheduleForceSyncCheck];
}

- (void)playerStateDidChange:(SPTPlayerState *)state {
    NSString *uri = SGURIString(state.track.URI);
    if (SGPlayerPlaybackIsRemote()) {
        [self stopForRemotePlayback];
        SGExternalAudioSetStatus(uri.length ? @"External audio: playing on another device"
                                            : @"Player state: no track URI");
        return;
    }
    BOOL enabled = SGHidden(SGKeyExternalAudio);
    double playbackSpeed = state.playbackSpeed;
    BOOL speedChanged = isfinite(playbackSpeed) && fabs(playbackSpeed) > 0.001
        && fabs(playbackSpeed - 1) > 0.001;
    BOOL singChanged = SGSingChangesSound();
    BOOL losslessEnabled = SGFlag(SGKeyLossless, NO);
    BOOL soundModified = speedChanged || singChanged;
    // The PCM chain carries Sing and speed; the AVPlayer fallback cannot, and ends when
    // either changes while it is already playing. A fresh song still tries the chain.
    BOOL fallbackCannotCarry = soundModified && _takenOver && !_pcmMode && !_pcmCapable
        && !_pendingSeek;
    if (!enabled || losslessEnabled || !uri.length || fallbackCannotCarry) {
        if (!uri.length) {
            SGExternalAudioSetStatus(@"Player state: no track URI");
        } else if (!enabled) {
            SGExternalAudioSetStatus(@"External audio: switch is off");
        } else if (losslessEnabled) {
            SGExternalAudioSetStatus(@"External audio: disabled while Lossless is enabled");
        } else if (speedChanged) {
            SGExternalAudioSetStatus(@"External audio: disabled while playback speed is changed");
        } else {
            SGExternalAudioSetStatus(@"External audio: disabled while Sing changes audio");
        }
        // an empty uri here is a transient report, not a song change: keep the session
        if ((_takenOver || _swapping) && uri.length) [self endTakeover];
        if (!enabled || losslessEnabled || soundModified) [self dropLastTrack];
        return;
    }
    if (!state.isPlaying || state.isPaused)
        SGExternalAudioSetStatus(@"Player state: track is not playing");
    if (![uri isEqualToString:_uri]) {
        // A new song: the old file belongs to the previous track, so it leaves at once while
        // Spotify's new track comes up; a long crossfade would overlap the two songs.
        [self endTakeoverQuick:YES];
        _uri = uri;
        _gaveUp = NO;
        _playbackFailures = 0;
        _excludedSource = nil;
        _lastPosition = 0;
        if (state.isPlaying && !state.isPaused && !_fetching)
            [self startPlaybackForState:state attempt:0];
        return;
    }
    // the same song. A taken-over session survives buffering blips and transient
    // non-playing reports: only a real pause, the feature switch or a sound modifier
    // ends it (above and in the mirror below)
    if (_takenOver) {
        if (_pendingSeek) {
            _pendingPlay = state.isPlaying && !state.isPaused;
            return;
        }
        if (state.isPaused) [self scheduleTransportPaused:YES];
        else if (state.isPlaying) [self scheduleTransportPaused:NO];
        return;
    }
    if (_fetching || _swapping) return;
    if (_gaveUp) return;
    if (state.isPlaying && !state.isPaused && !_player)
        [self startPlaybackForState:state attempt:0];
}

- (void)playerStateDidReport:(SPTPlayerState *)state {
    if (SGPlayerPlaybackIsRemote()) return;
    NSString *uri = SGURIString(state.track.URI);
    if (!uri.length || ![uri isEqualToString:_uri]) return;
    double position = SGSingSourcePosition(state);
    if (!_takenOver || !_player) {
        // Repeat-one and a manual restart send the same URI back to the beginning. The file
        // stays in the session cache, so the external source returns at once.
        if (_gaveUp && !_fetching && !_swapping && !_player && state.isPlaying && !state.isPaused
            && isfinite(position) && position >= 0 && position < 1
            && _lastPosition > 2) {
            _gaveUp = NO;
            _lastPosition = position;
            [self startPlaybackForState:state attempt:0];
            return;
        }
        if (isfinite(position)) _lastPosition = position;
        return;
    }
    if (isfinite(position)) _lastPosition = position;
    if (_pendingSeek) {
        _pendingPlay = state.isPlaying && !state.isPaused;
        return;
    }
    [self observePCMPosition:position state:state];
    if (state.isPaused) {
        [self scheduleTransportPaused:YES];
        return;
    }
    if (!state.isPlaying) return;
    [self scheduleTransportPaused:NO];
    if (_forceSync) return;  // the forced seek timer consumes this
    if (_fadeTimer || _handoffTimer) return;  // a glide or fallback alignment owns the player
    [self syncTakenOverPlayerForce:NO];
}

- (void)fetchAndTakeOver:(SPTPlayerState *)state attempt:(int)attempt {
    if (SGPlayerPlaybackIsRemote()) {
        _fetching = NO;
        return;
    }
    // The Wi-Fi-only gate: on the metered kind the fetch waits, Spotify's own audio
    // plays, and the monitor retries the moment the network becomes affordable.
    if (SGInt(SGKeyExternalAudioWiFiOnly, 1) && !sgExternalNotExpensive) {
        _fetching = NO;
        _gaveUp = YES;
        SGExternalAudioSetStatus(@"External audio: waiting for Wi-Fi");
        SGLog(@"external: the fetch waits for Wi-Fi");
        return;
    }
    // A song that recently came up empty stays empty for a while: the sources were
    // asked across the whole ladder and answered nothing worth taking.
    // The prefetch is already bringing this song down: let it land, then play it from
    // the cache instead of asking the sources a second time.
    if (_prefetching && [_prefetchUri isEqualToString:_uri]) {
        _fetching = NO;
        SGExternalAudioSetStatus(@"External audio: prefetch in flight");
        return;
    }
    NSDate *lastEmpty = _failedURIs[_uri];
    if (lastEmpty && -[lastEmpty timeIntervalSinceNow] < kSGEmptyTrackTTL) {
        // The song came up empty on a previous prefetch or fetch attempt, but the listener
        // is playing it now — retry the on-demand fetch instead of giving up entirely.
        SGLog(@"external: %@ came up empty recently; retrying on-demand fetch", _uri);
    }
    _fetching = YES;
    SGExternalAudioSetStatus(@"Track API: starting lookup");
    NSUInteger generation = [self advanceGeneration];
    SGExternalAudioFetchEpochBump();
    NSString *title = state.track.trackTitle ?: @"";
    NSString *artist = state.track.artistName ?: @"";
    NSString *album = [state.track.metadata isKindOfClass:NSDictionary.class]
        ? state.track.metadata[@"album_title"] : nil;
    NSInteger duration = state.duration > 0 ? (NSInteger)state.duration : 0;
    SGLog(@"external: asking for %@ — %@", title, artist);
    // the ISRC and the original name come from Spotify's own metadata service; the
    // chain starts the moment they are known, or at once when they are not
    NSString *uriForMeta = _uri;
    __weak typeof(self) weakSelf = self;
    SGExternalTrackMetaFetch(uriForMeta, ^(NSString *isrc, NSString *metaName) {
        SGExternalCoordinator *strong = weakSelf;
        if (!strong || ![strong isCurrentGeneration:generation]) return;
        if (isrc.length) SGLog(@"external: the track's isrc is %@", isrc);
        [strong fetchChain:title artist:artist album:album isrc:isrc duration:duration
            quality:SGExternalAudioPreferredQuality() generation:generation];
    });
}

- (void)fetchChain:(NSString *)title artist:(NSString *)artist album:(NSString *)album
              isrc:(NSString *)isrc duration:(NSInteger)duration quality:(NSInteger)quality
        generation:(NSUInteger)generation {
    NSString *skipSource = self->_excludedSource;
    self->_excludedSource = nil;
    SGExternalFetchStreamForTrack(_uri, title, artist, album ?: @"", isrc ?: @"", duration,
        quality, skipSource, ^(SGExternalStream *stream, NSString *error) {
            if (![self isCurrentGeneration:generation]) return;
            if (!stream) {
                self->_fetching = NO;
                self->_gaveUp = YES;
                if (self->_uri.length) self->_failedURIs[self->_uri] = [NSDate date];
                SGLog(@"external: nothing to play (%@)", error);
                return;
            }
            [self->_failedURIs removeObjectForKey:self->_uri];
            [self probeAndDownload:stream generation:generation attempt:0];
        });
}

// Geeked keeps the coordinator's shared session; zarz media rides its own
// ephemeral session so cookies/cache never cross between the sources.
- (NSURLSession *)downloadSessionForStream:(SGExternalStream *)stream {
    return [stream.source isEqualToString:@"zarz"] ? SGZarzURLSession() : NSURLSession.sharedSession;
}

- (void)probeAndDownload:(SGExternalStream *)stream
              generation:(NSUInteger)generation attempt:(int)attempt {
    if ([stream.url isFileURL]) {
        // The zarz client joins a multi-segment Atmos manifest into one file before
        // answering, so the local copy is already whole: adopt it into the cache, then
        // play from there.
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self isCurrentGeneration:generation]) return;
            SGExternalAudioSetStatus([NSString stringWithFormat:
                @"Media: joined file ready (%@)", stream.quality ?: @""]);
            self->_fetching = NO;
            NSString *source = stream.source.length ? stream.source : @"geeked";
            NSURL *file = [self cacheFileForURI:self->_uri codec:stream.codec source:source];
            if (![file.path isEqualToString:stream.url.path]) {
                [NSFileManager.defaultManager removeItemAtURL:file error:nil];
                if ([NSFileManager.defaultManager moveItemAtURL:stream.url toURL:file error:nil])
                    stream.url = file;
            }
            // The joined manifest is frequently a muxed FLAC in an MP4 wrapper: unwrap it
            // to native FLAC and name it by what it really is before AVPlayer sees it.
            NSURL *playable = SGExternalFlacRenamed(
                SGExternalFlacNormalized(stream, stream.url));
            if (!SGExternalFilePlayable(playable)) {
                [self retryOrGiveUp:generation attempt:attempt file:playable
                    reason:@"the joined file was not playable audio"];
                return;
            }
            NSString *cacheKey = [self cacheKeyForURI:self->_uri source:source];
            SGAudioTier tier = SGExternalTierForQuality(stream.quality);
            [self storeCacheEntry:@{
                @"file": playable,
                @"quality": stream.quality ?: @"",
                @"source": source,
                @"tier": @(tier)
            } forKey:cacheKey];
            [self replacePlaybackWithFile:playable tier:tier cacheKey:cacheKey];
            [self schedulePrefetch];
        });
        return;
    }
    // zarz answers are the gateway's own picks, already resolved by the ladder — the
    // probe's round trip only delayed the download, so the file comes straight down.
    if ([stream.source isEqualToString:@"zarz"]) {
        [self download:stream generation:generation attempt:attempt];
        return;
    }
    SGExternalAudioSetStatus(@"Media: checking stream URL");
    NSMutableURLRequest *probe = [[NSMutableURLRequest alloc] initWithURL:stream.url
        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
    [probe setValue:@"bytes=0-65535" forHTTPHeaderField:@"Range"];
    if ([stream.source isEqualToString:@"zarz"])
        [probe setValue:[NSString stringWithFormat:@"%@/%@", SGZarzClientName,
            SGZarzTidalAppVersion] forHTTPHeaderField:@"User-Agent"];
    [[[self downloadSessionForStream:stream] dataTaskWithRequest:probe
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSInteger status = ((NSHTTPURLResponse *)response).statusCode ?: -1;
                if (![self isCurrentGeneration:generation]) return;
                SGExternalAudioSetStatus([NSString stringWithFormat:@"Media probe: HTTP %ld",
                    (long)status]);
                if (!(status == 200 || status == 206) || !data.length) {
                    NSString *reason = [NSString stringWithFormat:@"the media probe failed (%ld, %@)",
                        (long)status, err.localizedDescription ?: @"no data"];
                    [self retryOrGiveUp:generation attempt:attempt file:nil reason:reason];
                    return;
                }
                [self download:stream generation:generation attempt:attempt];
            });
        }] resume];
}

- (void)download:(SGExternalStream *)stream generation:(NSUInteger)generation attempt:(int)attempt {
    SGExternalAudioSetStatus(@"Media: downloading stream");
    NSString *uri = _uri;
    NSURL *file = [self cacheFileForURI:uri codec:stream.codec source:
        stream.source.length ? stream.source : @"geeked"];
    NSError *removeError = nil;
    if ([NSFileManager.defaultManager fileExistsAtPath:file.path]
        && ![NSFileManager.defaultManager removeItemAtURL:file error:&removeError]) {
        [self retryOrGiveUp:generation attempt:attempt file:nil
            reason:[NSString stringWithFormat:@"could not replace the old file (%@)",
                removeError.localizedDescription ?: @"?"]];
        return;
    }
    [[[self downloadSessionForStream:stream] downloadTaskWithURL:stream.url
        completionHandler:^(NSURL *location, NSURLResponse *response, NSError *err) {
            NSInteger status = ((NSHTTPURLResponse *)response).statusCode ?: -1;
            if (![self isCurrentGeneration:generation]) return;
            SGExternalAudioSetStatus([NSString stringWithFormat:@"Media download: HTTP %ld",
                (long)status]);
            if (!location || (status != 200 && status != 206)) {
                [self retryOrGiveUp:generation attempt:attempt file:file
                    reason:[NSString stringWithFormat:@"the download failed (%ld, %@)",
                        (long)status, err.localizedDescription ?: @"no file"]];
                return;
            }
            NSError *error = nil;
            NSURL *playable = nil;
            if (stream.encryption) {
                NSString *keyHex = nil;
                NSDictionary *key = stream.encryption[@"key"];
                if ([key isKindOfClass:NSDictionary.class]) keyHex = key[@"value"];
                NSData *sealed = [NSData dataWithContentsOfURL:location
                    options:NSDataReadingMappedIfSafe error:&error];
                double reference = stream.durationMs > 0 ? stream.durationMs / 1000.0 : 0;
                SPTPlayerState *live = SGPlayerState();
                if (live && live.duration > 0) reference = live.duration;
                NSData *clear = nil;
                @try {
                    if (sealed) clear = SGExternalDecryptCENC(sealed, keyHex, reference, &error);
                } @catch (NSException *exception) {
                    error = [NSError errorWithDomain:@"SGExternalAudio" code:9 userInfo:
                        @{NSLocalizedDescriptionKey: exception.reason ?: @"decrypt exception"}];
                }
                if (!clear) {
                    [self giveUpCurrentFile:generation file:file
                        reason:[NSString stringWithFormat:@"decrypt failed (%@)",
                            error.localizedDescription ?: @"?"]];
                    return;
                }
                [clear writeToURL:file options:NSDataWritingAtomic error:&error];
                if (!error) {
                    playable = file;
                    // the clear copy of a FLAC item is a native FLAC file, whatever the
                    // server's codec field said
                    if (clear.length >= 4 && memcmp(clear.bytes, "fLaC", 4) == 0
                        && ![file.path hasSuffix:@".flac"]) {
                        NSURL *flacURL = [file.URLByDeletingPathExtension
                            URLByAppendingPathExtension:@"flac"];
                        if ([NSFileManager.defaultManager moveItemAtURL:file toURL:flacURL
                            error:nil])
                            playable = flacURL;
                    }
                }
            } else {
                if ([NSFileManager.defaultManager moveItemAtURL:location toURL:file error:&error])
                    playable = file;
                playable = SGExternalFlacNormalized(stream, playable);
            }
            if (!playable) {
                [self retryOrGiveUp:generation attempt:attempt file:file
                    reason:[NSString stringWithFormat:@"the file did not come together (%@)",
                        error.localizedDescription ?: @"?"]];
                return;
            }
            playable = SGExternalFlacRenamed(playable);
            // A file AVPlayer cannot even identify is rejected here, while a fresh source
            // can still answer, instead of failing the item after the handoff began.
            if (!SGExternalFilePlayable(playable)) {
                [self retryOrGiveUp:generation attempt:attempt file:playable
                    reason:@"the downloaded file was not playable audio"];
                return;
            }
            NSDictionary *attrs = [NSFileManager.defaultManager
                attributesOfItemAtPath:playable.path error:nil];
            SGLog(@"external: ready — %@ %@ (%lu bytes)", stream.quality, stream.codec,
                (unsigned long)[attrs[NSFileSize] unsignedLongValue]);
            SGExternalAudioSetStatus([NSString stringWithFormat:@"Media: file ready (%@, %lu bytes)",
                stream.quality, (unsigned long)[attrs[NSFileSize] unsignedLongValue]]);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (![self isCurrentGeneration:generation]) {
                    [NSFileManager.defaultManager removeItemAtURL:playable error:nil];
                    return;
                }
                _fetching = NO;
                NSString *source = stream.source.length ? stream.source : @"geeked";
                NSString *cacheKey = [self cacheKeyForURI:_uri source:source];
                SGAudioTier tier = SGExternalTierForQuality(stream.quality);
                [self storeCacheEntry:@{
                    @"file": playable,
                    @"quality": stream.quality ?: @"",
                    @"source": source,
                    @"tier": @(tier)
                } forKey:cacheKey];
                [self replacePlaybackWithFile:playable tier:tier cacheKey:cacheKey];
                [self schedulePrefetch];
            });
        }] resume];
}

// The lyrics' line taps and the scrubber's lands seek Spotify's player through this
// controller; a seek while the takeover holds moves the file at once (the next report
// would take a moment, and the drift it leaves is heard).
@end

static SGExternalCoordinator *sg_coordinator;

// A fetch that waited for Wi-Fi tries again the moment the network becomes affordable.

BOOL SGExternalAudioPlaying(void) {
    return sg_coordinator && [sg_coordinator isPlayingExternally];
}

NSInteger SGExternalAudioPlayingQuality(void) {
    return sg_coordinator ? [sg_coordinator playingQuality] : SGExternalAudioQualityNone;
}

void SGExternalAudioClearCache(void) {
    void (^clear)(void) = ^{
        if (sg_coordinator) [sg_coordinator clearCache];
    };
    if (NSThread.isMainThread) clear();
    else dispatch_async(dispatch_get_main_queue(), clear);
}

NSInteger SGExternalAudioPreferredQuality(void) {
    NSString *first = SGExternalAudioLadderRead().firstObject;
    if ([first isEqualToString:@"HI_RES_LOSSLESS"]) return SGExternalAudioQualityHiResLossless;
    if ([first isEqualToString:@"LOSSLESS"]) return SGExternalAudioQualityLossless;
    if ([first isEqualToString:@"HIGH"]) return SGExternalAudioQualityHigh;
    return SGExternalAudioQualityDolbyAtmos;   // the Atmos rungs
}

void SGExternalAudioSelectQuality(NSInteger quality) {
    if (quality < SGExternalAudioQualityDolbyAtmos || quality > SGExternalAudioQualityHigh) return;
    void (^apply)(void) = ^{
        if (!sg_coordinator) {
            SGSetInt(SGKeyExternalAudioQuality, quality);
            return;
        }
        [sg_coordinator selectQuality:quality];
    };
    if (NSThread.isMainThread) apply();
    else dispatch_async(dispatch_get_main_queue(), apply);
}

%hook SPTEsperantoPlayer
- (id)seekTo:(double)position relative:(long long)relative options:(id)options
   creatorTimestampPositionMs:(double)creator {
    [sg_coordinator seekCommand];
    return %orig;
}
%end

// Spotify's own cosmos calls ride this transport; the instance is what the metadata
// fetch uses (Vitrine DJ's playlist calls prove the door works from the mod's side).
%hook SPTEsperantoCosmosTransport
- (id)callSingle:(NSString *)service method:(NSString *)method payload:(NSData *)payload
      onResponse:(void (^)(NSData *))done {
    sgCosmosTransport = self;
    return %orig;
}
- (id)callStream:(NSString *)service method:(NSString *)method payload:(NSData *)payload
          onResponse:(BOOL (^)(NSData *))next {
    sgCosmosTransport = self;
    return %orig;
}
%end

%ctor {
    SGExternalAudioSetStatus(@"Coordinator: loaded");
    %init;
    // The manual sync offset is gone — the per-format leads cover it. Drop a value an
    // older build stored, so it cannot skew the sound with no row left to undo it.
    NSUserDefaults *sgDefaults = NSUserDefaults.standardUserDefaults;
    [sgDefaults removeObjectForKey:@"spotifyglass.externalAudio.syncOffset"];
    // The speed switches exist to be turned off, so they read on until then.
    if (![sgDefaults objectForKey:SGKeyExternalAudioPrefetch])
        [sgDefaults setBool:YES forKey:SGKeyExternalAudioPrefetch];
    if (![sgDefaults objectForKey:SGKeyExternalAudioWiFiOnly])
        [sgDefaults setBool:YES forKey:SGKeyExternalAudioWiFiOnly];
    if (![sgDefaults objectForKey:SGKeyExternalAudioCellular320])
        [sgDefaults setBool:YES forKey:SGKeyExternalAudioCellular320];
    // The network kind, for the Wi-Fi-only gate; arriving Wi-Fi retries a waiting fetch.
    static nw_path_monitor_t sgPathMonitor;
    sgPathMonitor = nw_path_monitor_create();
    nw_path_monitor_set_queue(sgPathMonitor, dispatch_get_main_queue());
    nw_path_monitor_set_update_handler(sgPathMonitor, ^(nw_path_t path) {
        BOOL ok = nw_path_get_status(path) == nw_path_status_satisfied
            && !nw_path_is_expensive(path) && !nw_path_is_constrained(path);
        BOOL constrained = nw_path_is_constrained(path);
        dispatch_async(dispatch_get_main_queue(), ^{
            sgExternalConstrained = constrained;
            BOOL was = sgExternalNotExpensive;
            sgExternalNotExpensive = ok;
            if (ok && !was && sg_coordinator) [sg_coordinator retryAfterNetworkChange];
        });
    });
    nw_path_monitor_start(sgPathMonitor);
    dispatch_async(dispatch_get_main_queue(), ^{
        sg_coordinator = [SGExternalCoordinator new];
        SGAddPlayerStateObserver(sg_coordinator);
        [NSNotificationCenter.defaultCenter addObserverForName:
            SGPlayerPlaybackLocationDidChangeNotification object:nil queue:NSOperationQueue.mainQueue
            usingBlock:^(NSNotification *note) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!sg_coordinator) return;
                    if (SGPlayerPlaybackIsRemote()) {
                        [sg_coordinator stopForRemotePlayback];
                        SGExternalAudioSetStatus(@"External audio: playing on another device");
                        return;
                    }
                    SPTPlayerState *live = SGPlayerState();
                    if (live) [sg_coordinator playerStateDidChange:live];
                });
            }];
        SPTPlayerState *state = SGPlayerState();
        if (state) [sg_coordinator playerStateDidChange:state];
        else SGExternalAudioSetStatus(@"Coordinator: waiting for player state");
        // Warm the zarz sessions so the first song does not pay the gate, and keep them
        // past their refresh point while the feature is in use.
        if (SGHidden(SGKeyExternalAudio) && [SGExternalAudioSourcesRead() containsObject:@"zarz"]) {
            SGZarzEnsureSession(@"tidal", SGZarzTidalAppVersion, ^(SGZarzSessionState *s, NSString *e) {});
            SGZarzEnsureSession(@"qobuz", SGZarzQobuzAppVersion, ^(SGZarzSessionState *s, NSString *e) {});
        }
        __block BOOL lastEnabled = SGHidden(SGKeyExternalAudio);
        SGObservePrefs(^{
            dispatch_async(dispatch_get_main_queue(), ^{
                // Spotify writes defaults constantly; only the feature switch means
                // anything here — switching it off returns the sound at once
                BOOL enabled = SGHidden(SGKeyExternalAudio);
                if (enabled == lastEnabled) return;
                lastEnabled = enabled;
                [sg_coordinator dropLastTrack];
                if (SGPlayerState()) [sg_coordinator playerStateDidChange:SGPlayerState()];
            });
        });
    });
}
