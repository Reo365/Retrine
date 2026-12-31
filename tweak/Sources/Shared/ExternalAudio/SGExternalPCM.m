#import "SGExternalPCM.h"
#import "Core/SGLog.h"
#import "Shared/Player/SpeedPitch.h"
#import <AudioToolbox/AudioToolbox.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <UIKit/UIKit.h>
#import <stdatomic.h>
#import <pthread.h>
#import <math.h>
#import <string.h>
#import <sys/time.h>

// About 11 s at 96 kHz and 24 s at 44.1 kHz, stereo Float32: 8 MiB.
#define SG_EXT_PCM_RING (1u << 20)
#define SG_EXT_PCM_CHUNK 8192u
// Decode at most this far ahead of what the render chain has consumed. The old full-ring
// fill decoded over 20 s ahead at start and after every seek, a needless CPU/heat burst;
// Sing's held lead is at most about 5 s, so 8 s leaves comfortable headroom.
static const double kSGExternalPCMLookaheadSeconds = 8.0;
// How long the first ring fill waits at start before proceeding with whatever decoded.
// Kept short so a slow software decoder (Atmos/E-AC-3) does not block the main thread.
static const double kSGExternalPCMStartWait = 0.08;
// Crossfade from Spotify's own slice to the file after a start/seek so the frame jump
// does not click; the rings are already at the same track position.
static const double kSGExternalPCMFadeSeconds = 0.03;

typedef struct SGExternalPCMSession {
    ExtAudioFileRef file;
    BOOL assetDecoder;          // AVAssetReader (decodes formats ExtAudioFile cannot, and downmixes)
    void *asset;                // retained AVURLAsset for the asset reader path
    void *reader;               // retained AVAssetReader
    void *output;               // retained AVAssetReaderTrackOutput
    void *pending;              // retained CMSampleBuffer waiting to be copied
    size_t pendingOffset;
    size_t pendingLength;
    double rate;
    double fileRate;
    uint64_t totalFrames;
    uint64_t lookaheadFrames;
    float *left;
    float *right;
    pthread_t thread;
    pthread_mutex_t lock;
    pthread_cond_t cond;
    atomic_bool stop;
    atomic_bool failed;
    atomic_bool eof;
    atomic_bool earlyEnd;
    atomic_bool firstReady;
    atomic_uint_fast64_t ringStart;
    atomic_uint_fast64_t ringEnd;
    atomic_uint_fast64_t readAt;
    atomic_uint_fast64_t rendered;
    atomic_uint_fast64_t seekSerial;
    atomic_uint_fast64_t seekTarget;
    atomic_uint_fast64_t rebaseSerial;
    atomic_uint_fast64_t rebaseFrame;
} SGExternalPCMSession;

// _Atomic pointer to the live session; readers are counted around every access so the
// control side can stop and free it without a render callback touching freed memory.
static _Atomic(SGExternalPCMSession *) sgActive;
static atomic_uint sgReaders;
static SGPlayerSourceSelector sgPreviousSelector;
static pthread_mutex_t sgControl = PTHREAD_MUTEX_INITIALIZER;

// Render-thread only: the epoch/sourceFrame anchor of the file timeline.
static SGExternalPCMSession *sgRenderSession;
static uint64_t sgRenderSerial;
static uint64_t sgRenderEpoch;
static uint64_t sgRenderAnchorSource;
static uint64_t sgRenderAnchorFrame;
static uint64_t sgRenderNext;
static uint64_t sgRenderSourceNext;
static AudioUnit sgRenderOutput;
static double sgRenderRate;
static uint32_t sgRenderFade;
static uint32_t sgRenderFadeTotal;
static BOOL sgRenderAnchored;
static BOOL sgRenderHaveSource;

static void fail(NSString **error, NSString *message) {
    if (error) *error = message;
}

static void waitSeconds(pthread_cond_t *cond, pthread_mutex_t *lock, double seconds) {
    struct timeval now;
    gettimeofday(&now, NULL);
    long long ns = now.tv_usec * 1000LL + (long long)llround(MAX(seconds, 0.001) * 1e9);
    struct timespec ts;
    ts.tv_sec = now.tv_sec + (time_t)(ns / 1000000000LL);
    ts.tv_nsec = (long)(ns % 1000000000LL);
    pthread_cond_timedwait(cond, lock, &ts);
}

static void notifyWorker(SGExternalPCMSession *s) {
    pthread_mutex_lock(&s->lock);
    pthread_cond_broadcast(&s->cond);
    pthread_mutex_unlock(&s->lock);
}

static void stopWorker(SGExternalPCMSession *s) {
    if (s->thread) pthread_join(s->thread, NULL);
}

static void releaseObjc(void **slot) {
    if (!*slot) return;
    id obj = (__bridge_transfer id)*slot;
    (void)obj;
    *slot = NULL;
}

static void releaseCF(void **slot) {
    if (!*slot) return;
    CFRelease((CFTypeRef)*slot);
    *slot = NULL;
}

static void readerClose(SGExternalPCMSession *s) {
    releaseCF(&s->pending);
    s->pendingOffset = 0;
    s->pendingLength = 0;
    releaseObjc(&s->output);
    releaseObjc(&s->reader);
}

static BOOL readerOpen(SGExternalPCMSession *s, uint64_t frame) {
    readerClose(s);
    AVURLAsset *asset = (__bridge AVURLAsset *)s->asset;
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    NSError *error = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:&error];
    if (!reader || !track) {
        SGLog(@"external: PCM reader cannot open the file (%@)", error.localizedDescription ?: @"no audio track");
        return NO;
    }
    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVSampleRateKey: @(s->rate),
        AVNumberOfChannelsKey: @2,
        AVLinearPCMBitDepthKey: @32,
        AVLinearPCMIsFloatKey: @YES,
        AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsNonInterleaved: @NO,
    };
    AVAssetReaderTrackOutput *output = [[AVAssetReaderTrackOutput alloc] initWithTrack:track outputSettings:settings];
    output.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:output]) {
        SGLog(@"external: PCM reader refuses the audio track");
        return NO;
    }
    [reader addOutput:output];
    CMTime start = CMTimeMakeWithSeconds((double)frame / s->rate, (int32_t)llround(s->rate));
    reader.timeRange = CMTimeRangeMake(start, kCMTimePositiveInfinity);
    if (![reader startReading]) {
        SGLog(@"external: PCM reader could not start (%@)", reader.error.localizedDescription ?: @"?");
        return NO;
    }
    s->reader = (__bridge_retained void *)reader;
    s->output = (__bridge_retained void *)output;
    return YES;
}

// Copies up to `want` stereo interleaved Float32 frames into split `left`/`right`.
// `inter` must hold `want` * 2 floats. Returns noErr with *gotOut = 0 at end of stream.
static OSStatus readerRead(SGExternalPCMSession *s, UInt32 want, float *left, float *right,
                           float *inter, UInt32 *gotOut) {
    *gotOut = 0;
    AVAssetReader *reader = (__bridge AVAssetReader *)s->reader;
    AVAssetReaderTrackOutput *output = (__bridge AVAssetReaderTrackOutput *)s->output;
    while (*gotOut < want) {
        if (!s->pending) {
            CMSampleBufferRef next = [output copyNextSampleBuffer];
            if (!next) {
                if (reader.status == AVAssetReaderStatusFailed) {
                    SGLog(@"external: PCM reader failed (%@)", reader.error.localizedDescription ?: @"?");
                    return -1;
                }
                break;
            }
            CMBlockBufferRef block = CMSampleBufferGetDataBuffer(next);
            size_t length = block ? CMBlockBufferGetDataLength(block) : 0;
            if (!length) {
                CFRelease(next);
                continue;
            }
            s->pending = (void *)next;
            s->pendingOffset = 0;
            s->pendingLength = length;
        }
        size_t availBytes = s->pendingLength - s->pendingOffset;
        UInt32 framesAvail = (UInt32)(availBytes / (2 * sizeof(float)));
        if (!framesAvail) {
            releaseCF(&s->pending);
            s->pendingOffset = s->pendingLength = 0;
            continue;
        }
        UInt32 take = MIN(want - *gotOut, framesAvail);
        CMSampleBufferRef sb = (CMSampleBufferRef)s->pending;
        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sb);
        size_t bytes = take * 2 * sizeof(float);
        if (!block || CMBlockBufferCopyDataBytes(block, s->pendingOffset, bytes, inter + *gotOut * 2) != kCMBlockBufferNoErr) {
            SGLog(@"external: PCM reader could not copy decoded frames");
            return -1;
        }
        s->pendingOffset += bytes;
        *gotOut += take;
        if (s->pendingOffset >= s->pendingLength) {
            releaseCF(&s->pending);
            s->pendingOffset = s->pendingLength = 0;
        }
    }
    for (UInt32 i = 0; i < *gotOut; i++) {
        left[i] = inter[2 * i];
        right[i] = inter[2 * i + 1];
    }
    return noErr;
}

static void *sgExternalPCMWorker(void *arg) {
    SGExternalPCMSession *s = arg;
    float *l = malloc(SG_EXT_PCM_CHUNK * sizeof(float));
    float *r = malloc(SG_EXT_PCM_CHUNK * sizeof(float));
    float *inter = malloc(SG_EXT_PCM_CHUNK * 2 * sizeof(float));
    if (!l || !r || !inter) {
        free(l);
        free(r);
        free(inter);
        SGLog(@"external: PCM source has no memory for its decode buffers");
        atomic_store(&s->failed, true);
        notifyWorker(s);
        return NULL;
    }
    uint64_t curSeek = atomic_load_explicit(&s->seekSerial, memory_order_acquire);
    uint64_t end = atomic_load_explicit(&s->seekTarget, memory_order_acquire);
    BOOL needSeek = YES;
    while (!atomic_load_explicit(&s->stop, memory_order_acquire)) {
        uint64_t latest = atomic_load_explicit(&s->seekSerial, memory_order_acquire);
        if (latest != curSeek) {
            curSeek = latest;
            end = atomic_load_explicit(&s->seekTarget, memory_order_acquire);
            needSeek = YES;
        }
        if (needSeek) {
            OSStatus st = noErr;
            if (s->assetDecoder) {
                if (!readerOpen(s, end)) {
                    atomic_store(&s->failed, true);
                    notifyWorker(s);
                    break;
                }
            } else {
                st = ExtAudioFileSeek(s->file, (SInt64)llround(end * s->fileRate / s->rate));
            }
            if (st) {
                SGLog(@"external: PCM source seek to %llu failed (%d)",
                    (unsigned long long)end, (int)st);
                atomic_store(&s->failed, true);
                notifyWorker(s);
                break;
            }
            needSeek = NO;
        }
        // If the reader ran far ahead of the decoder (a severe underrun), start again
        // shortly ahead of where it plays instead of decoding through the gap.
        uint64_t reading = MAX(atomic_load_explicit(&s->readAt, memory_order_relaxed),
                               atomic_load_explicit(&s->ringStart, memory_order_acquire));
        if (reading < s->totalFrames && reading > end + (uint64_t)(s->rate / 2)) {
            uint64_t next = reading + (uint64_t)(s->rate / 4);
            BOOL applied = NO;
            pthread_mutex_lock(&s->lock);
            if (atomic_load_explicit(&s->seekSerial, memory_order_acquire) == curSeek
                && !atomic_load_explicit(&s->stop, memory_order_acquire)) {
                atomic_store(&s->eof, false);
                atomic_store(&s->earlyEnd, false);
                if (next >= s->totalFrames) {
                    end = s->totalFrames;
                    atomic_store_explicit(&s->ringStart, end, memory_order_release);
                    atomic_store_explicit(&s->ringEnd, end, memory_order_release);
                    atomic_store_explicit(&s->readAt, end, memory_order_relaxed);
                    atomic_store(&s->eof, true);
                } else {
                    end = next;
                    atomic_store_explicit(&s->ringStart, end, memory_order_release);
                    atomic_store_explicit(&s->ringEnd, end, memory_order_release);
                    atomic_store_explicit(&s->readAt, end, memory_order_relaxed);
                    needSeek = YES;
                }
                applied = YES;
            }
            pthread_mutex_unlock(&s->lock);
            if (applied) continue;
        }
        if (end >= s->totalFrames) {
            atomic_store(&s->eof, true);
            pthread_mutex_lock(&s->lock);
            waitSeconds(&s->cond, &s->lock, 0.5);
            pthread_mutex_unlock(&s->lock);
            continue;
        }
        uint64_t read = MAX(atomic_load_explicit(&s->readAt, memory_order_relaxed),
                            atomic_load_explicit(&s->ringStart, memory_order_acquire));
        // Keep a bounded lookahead ahead of the reader; park when it is full, and wake on a
        // timed wait so the reader does not need to lock from the render thread.
        if (end > read + s->lookaheadFrames) {
            uint64_t buffered = end > read ? end - read : 0;
            double seconds = buffered > s->lookaheadFrames
                ? (double)(buffered - s->lookaheadFrames) / s->rate : 0.02;
            seconds = MIN(MAX(seconds, 0.02), 2.0);
            pthread_mutex_lock(&s->lock);
            if (atomic_load_explicit(&s->seekSerial, memory_order_acquire) == curSeek)
                waitSeconds(&s->cond, &s->lock, seconds);
            pthread_mutex_unlock(&s->lock);
            continue;
        }
        UInt32 want = (UInt32)MIN((uint64_t)SG_EXT_PCM_CHUNK, s->totalFrames - end);
        UInt32 got = 0;
        OSStatus st = noErr;
        if (s->assetDecoder) {
            st = readerRead(s, want, l, r, inter, &got);
        } else {
            struct { AudioBufferList list; AudioBuffer second; } buffers = {
                {2, {{1, want * 4, l}}}, {1, want * 4, r}
            };
            got = want;
            st = ExtAudioFileRead(s->file, &got, &buffers.list);
        }
        if (st) {
            SGLog(@"external: PCM source decode failed at %llu (%d)",
                (unsigned long long)end, (int)st);
            atomic_store(&s->failed, true);
            notifyWorker(s);
            break;
        }
        if (!got) {
            // A trailing rounding frame is normal; a real gap before the declared length
            // means the file ended early and the source should be asked for another one.
            if (end + (uint64_t)(s->rate / 4) < s->totalFrames) {
                SGLog(@"external: PCM source ended at %.1f s of %.1f s",
                    (double)end / s->rate, (double)s->totalFrames / s->rate);
                atomic_store(&s->earlyEnd, true);
            }
            atomic_store(&s->eof, true);
            notifyWorker(s);
            pthread_mutex_lock(&s->lock);
            waitSeconds(&s->cond, &s->lock, 0.5);
            pthread_mutex_unlock(&s->lock);
            continue;
        }
        pthread_mutex_lock(&s->lock);
        if (atomic_load_explicit(&s->seekSerial, memory_order_acquire) != curSeek
            || atomic_load_explicit(&s->stop, memory_order_acquire)) {
            pthread_mutex_unlock(&s->lock);
            continue;
        }
        uint64_t slot = end % SG_EXT_PCM_RING;
        UInt32 first = (UInt32)MIN((uint64_t)got, (uint64_t)SG_EXT_PCM_RING - slot);
        memcpy(s->left + slot, l, first * sizeof(float));
        memcpy(s->right + slot, r, first * sizeof(float));
        if (got > first) {
            memcpy(s->left, l + first, (got - first) * sizeof(float));
            memcpy(s->right, r + first, (got - first) * sizeof(float));
        }
        uint64_t newEnd = end + got;
        if (newEnd > SG_EXT_PCM_RING) {
            uint64_t minStart = newEnd - SG_EXT_PCM_RING;
            if (atomic_load_explicit(&s->ringStart, memory_order_relaxed) < minStart)
                atomic_store_explicit(&s->ringStart, minStart, memory_order_release);
        }
        atomic_store_explicit(&s->ringEnd, newEnd, memory_order_release);
        end = newEnd;
        atomic_store_explicit(&s->firstReady, true, memory_order_release);
        pthread_cond_broadcast(&s->cond);
        pthread_mutex_unlock(&s->lock);
    }
    free(l);
    free(r);
    free(inter);
    return NULL;
}

static void sgExternalSelector(AudioUnit output, uint64_t epoch, double sourceFrame,
                               double sampleRate, UInt32 frames, AudioBufferList *data) {
    // Admit the reader before loading the session: stopLocked exchanges sgActive and then
    // waits for sgReaders to drain, so the session stays alive while this callback uses it.
    atomic_fetch_add_explicit(&sgReaders, 1, memory_order_seq_cst);
    SGExternalPCMSession *s = atomic_load_explicit(&sgActive, memory_order_seq_cst);
    if (!s || !epoch || !frames || !data || data->mNumberBuffers != 2
        || !data->mBuffers[0].mData || !data->mBuffers[1].mData
        || data->mBuffers[0].mNumberChannels != 1 || data->mBuffers[1].mNumberChannels != 1
        || data->mBuffers[0].mDataByteSize < frames * sizeof(float)
        || data->mBuffers[1].mDataByteSize < frames * sizeof(float)
        || !isfinite(sampleRate) || fabs(sampleRate - s->rate) > 0.5
        || !isfinite(sourceFrame) || sourceFrame < 0.0
        || sourceFrame >= 9007199254740992.0
        || atomic_load_explicit(&s->failed, memory_order_acquire)) goto done;
    uint64_t sourceAt = (uint64_t)sourceFrame;
    if (sourceAt + frames < sourceAt) goto done;
    uint64_t serial = atomic_load_explicit(&s->rebaseSerial, memory_order_acquire);
    BOOL rebased = !sgRenderAnchored || sgRenderSession != s || sgRenderSerial != serial;
    sgRenderFadeTotal = (uint32_t)MAX(1.0, llround(s->rate * kSGExternalPCMFadeSeconds));
    if (rebased) {
        // A fresh session or an explicit seek/start names the file frame that belongs at
        // the source frames arriving now.
        uint64_t frame = atomic_load_explicit(&s->rebaseFrame, memory_order_acquire);
        if (frame >= s->totalFrames)
            frame = s->totalFrames ? s->totalFrames - 1 : 0;
        sgRenderAnchorSource = sourceAt;
        sgRenderAnchorFrame = frame;
        sgRenderFade = sgRenderFadeTotal;
        sgRenderAnchored = YES;
    } else if (!sgRenderHaveSource || epoch != sgRenderEpoch || output != sgRenderOutput
               || fabs(sampleRate - sgRenderRate) > 0.5 || sourceAt != sgRenderSourceNext) {
        // The output was rebuilt, its source epoch changed, or Spotify skipped a silent
        // span. Keep the file's timeline where it was and re-anchor to the frames now.
        sgRenderAnchorSource = sourceAt;
        sgRenderAnchorFrame = sgRenderNext;
        sgRenderFade = sgRenderFadeTotal;
    }
    sgRenderSession = s;
    sgRenderSerial = serial;
    sgRenderEpoch = epoch;
    sgRenderOutput = output;
    sgRenderRate = sampleRate;
    sgRenderHaveSource = YES;
    sgRenderSourceNext = sourceAt + frames;
    uint64_t at = sgRenderAnchorFrame + (sourceAt - sgRenderAnchorSource);
    if (at < sgRenderAnchorFrame) at = sgRenderAnchorFrame;
    sgRenderNext = at + frames;
    if (sgRenderNext < at) sgRenderNext = at;
    atomic_store_explicit(&s->rendered, sgRenderNext, memory_order_relaxed);
    atomic_store_explicit(&s->readAt, at, memory_order_relaxed);
    // Read end before start: the writer publishes a skipped start before its end, so this
    // order never combines an old start with a new end and admits a missing gap.
    uint64_t end = atomic_load_explicit(&s->ringEnd, memory_order_acquire);
    uint64_t start = atomic_load_explicit(&s->ringStart, memory_order_acquire);
    if (at >= start && at <= end && frames <= end - at && frames <= SG_EXT_PCM_RING) {
        float *outL = data->mBuffers[0].mData, *outR = data->mBuffers[1].mData;
        uint64_t slot = at % SG_EXT_PCM_RING;
        if (!sgRenderFade) {
            UInt32 first = (UInt32)MIN((uint64_t)frames, (uint64_t)SG_EXT_PCM_RING - slot);
            memcpy(outL, s->left + slot, first * sizeof(float));
            memcpy(outR, s->right + slot, first * sizeof(float));
            if (frames > first) {
                memcpy(outL + first, s->left, (frames - first) * sizeof(float));
                memcpy(outR + first, s->right, (frames - first) * sizeof(float));
            }
        } else {
            const float *sl = s->left, *sr = s->right;
            for (UInt32 i = 0; i < frames; ++i) {
                uint64_t pos = (slot + i) % SG_EXT_PCM_RING;
                float wet = sgRenderFade > i
                    ? 1.0f - (float)(sgRenderFade - i) / (float)sgRenderFadeTotal : 1.0f;
                outL[i] = outL[i] * (1.0f - wet) + sl[pos] * wet;
                outR[i] = outR[i] * (1.0f - wet) + sr[pos] * wet;
            }
            sgRenderFade = frames >= sgRenderFade ? 0 : sgRenderFade - frames;
        }
    } else {
        // The decoder has not reached this span yet (a seek, or the first fill after start):
        // leave Spotify's own samples in place and fade in once the ring catches up.
        sgRenderFade = sgRenderFadeTotal;
    }
done:
    atomic_fetch_sub_explicit(&sgReaders, 1, memory_order_seq_cst);
}

static void disposeSession(SGExternalPCMSession *s) {
    if (!s) return;
    stopWorker(s);
    readerClose(s);
    releaseObjc(&s->asset);
    if (s->file) ExtAudioFileDispose(s->file);
    free(s->left);
    free(s->right);
    pthread_cond_destroy(&s->cond);
    pthread_mutex_destroy(&s->lock);
    free(s);
}

static void stopLocked(void) {
    SGExternalPCMSession *s = atomic_load_explicit(&sgActive, memory_order_seq_cst);
    if (!s) {
        if (sgPreviousSelector) {
            SGPlayerSourceSelector previous = sgPreviousSelector;
            sgPreviousSelector = NULL;
            SGPlayerSetSourceSelector(previous != sgExternalSelector ? previous : NULL);
        }
        return;
    }
    SGPlayerSetSourceSelectorActive(NO);
    s = atomic_exchange_explicit(&sgActive, NULL, memory_order_seq_cst);
    if (!s) return;
    atomic_store_explicit(&s->stop, true, memory_order_release);
    pthread_mutex_lock(&s->lock);
    pthread_cond_broadcast(&s->cond);
    pthread_mutex_unlock(&s->lock);
    for (int i = 0; i < 5000 && atomic_load_explicit(&sgReaders, memory_order_seq_cst) > 0; i++)
        usleep(100);
    disposeSession(s);
    sgRenderSession = NULL;
    sgRenderEpoch = 0;
    sgRenderAnchored = NO;
    sgRenderHaveSource = NO;
    sgRenderNext = 0;
    sgRenderAnchorSource = 0;
    sgRenderAnchorFrame = 0;
    sgRenderFade = 0;
    sgRenderFadeTotal = 0;
    if (sgPreviousSelector && sgPreviousSelector != sgExternalSelector)
        SGPlayerSetSourceSelector(sgPreviousSelector);
    else
        SGPlayerSetSourceSelector(NULL);
    sgPreviousSelector = NULL;
}

BOOL SGExternalPCMCanPlay(NSURL *file, NSString **reason) {
    if (!file.isFileURL) { fail(reason, @"not a local file"); return NO; }
    NSString *extReason = nil;
    ExtAudioFileRef f = NULL;
    OSStatus st = ExtAudioFileOpenURL((__bridge CFURLRef)file, &f);
    if (st || !f) {
        extReason = [NSString stringWithFormat:@"open failed (%d)", (int)st];
    } else {
        AudioStreamBasicDescription source = {0};
        UInt32 size = sizeof source;
        SInt64 frames = 0;
        st = ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileDataFormat, &size, &source);
        if (!st) {
            size = sizeof frames;
            st = ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileLengthFrames, &size, &frames);
        }
        BOOL ok = !st && source.mChannelsPerFrame == 2 && frames > 0
            && source.mSampleRate >= 8000 && source.mSampleRate <= 192000;
        if (ok) {
            AudioStreamBasicDescription client = {source.mSampleRate, kAudioFormatLinearPCM,
                kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                4, 1, 4, 2, 32, 0};
            st = ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof client, &client);
            if (!st) {
                ExtAudioFileDispose(f);
                return YES;
            }
            extReason = [NSString stringWithFormat:@"client format failed (%d)", (int)st];
        } else if (st) {
            extReason = [NSString stringWithFormat:@"format failed (%d)", (int)st];
        } else if (source.mChannelsPerFrame != 2) {
            extReason = [NSString stringWithFormat:@"%u channels", (unsigned)source.mChannelsPerFrame];
        } else {
            extReason = @"not decodable as stereo PCM";
        }
        ExtAudioFileDispose(f);
    }
    // AVFoundation opens and decodes containers/codecs ExtAudioFile refuses (fragmented MP4,
    // Dolby Atmos/E-AC-3, other multichannel tracks) and downmixes them to stereo Float32.
    // Dolby Digital / Dolby Digital Plus / Atmos must pass through AVPlayer untouched so the
    // system can show the Dolby Atmos indicator. Decoding them to PCM would lose the Atmos
    // metadata and the indicator would never light up.
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:file
        options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    double seconds = CMTimeGetSeconds(asset.duration);
    if (track) {
        for (id fmtDesc in track.formatDescriptions) {
            CMAudioFormatDescriptionRef audioDesc = (__bridge CMAudioFormatDescriptionRef)fmtDesc;
            const AudioStreamBasicDescription *asd = CMAudioFormatDescriptionGetStreamBasicDescription(audioDesc);
            // kAudioFormatAC3 = 'ac-3', kAudioFormatEAC3 = 'eac3' — character literals avoid
            // SDKs where the named constants are not declared.
            if (asd && (asd->mFormatID == (UInt32)kAudioFormatAC3 || asd->mFormatID == 0x65616333 /* 'eac3' */)) {
                fail(reason, @"Dolby Digital/EAC3 — preserve Atmos passthrough via AVPlayer");
                return NO;
            }
        }
    }
    if (track && isfinite(seconds) && seconds > 0) return YES;
    fail(reason, [NSString stringWithFormat:@"%@; AVFoundation: %@", extReason ?: @"?",
        track ? @"invalid duration" : @"no audio track"]);
    return NO;
}

BOOL SGExternalPCMStart(NSURL *file, double positionSeconds, double rate,
                        double durationSeconds, NSString **error) {
    pthread_mutex_lock(&sgControl);
    stopLocked();
    if (!file.isFileURL || !isfinite(rate) || rate < 8000 || rate > 192000) {
        fail(error, @"invalid file or output rate");
        pthread_mutex_unlock(&sgControl);
        return NO;
    }
    ExtAudioFileRef f = NULL;
    AudioStreamBasicDescription source = {0};
    SInt64 fileFrames = 0;
    OSStatus st = ExtAudioFileOpenURL((__bridge CFURLRef)file, &f);
    BOOL extOK = NO;
    if (!st && f) {
        UInt32 size = sizeof source;
        st = ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileDataFormat, &size, &source);
        if (!st) {
            size = sizeof fileFrames;
            st = ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileLengthFrames, &size, &fileFrames);
        }
        BOOL formatOK = !st && source.mChannelsPerFrame == 2 && fileFrames > 0
            && source.mSampleRate >= 8000 && source.mSampleRate <= 192000;
        AudioStreamBasicDescription client = {rate, kAudioFormatLinearPCM,
            kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
            4, 1, 4, 2, 32, 0};
        if (formatOK)
            st = ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof client, &client);
        extOK = formatOK && st == noErr;
    }
    if (!extOK && f) {
        ExtAudioFileDispose(f);
        f = NULL;
    }
    AVURLAsset *asset = nil;
    uint64_t total = 0;
    if (extOK) {
        total = (uint64_t)floor((double)fileFrames * rate / source.mSampleRate);
    } else {
        asset = [AVURLAsset URLAssetWithURL:file
            options:@{AVURLAssetPreferPreciseDurationAndTimingKey: @YES}];
        AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
        double seconds = CMTimeGetSeconds(asset.duration);
        if (!track || !isfinite(seconds) || seconds <= 0) {
            fail(error, @"no decodable audio track");
            pthread_mutex_unlock(&sgControl);
            return NO;
        }
        total = (uint64_t)floor(seconds * rate);
        source.mSampleRate = rate;
    }
    if (total < 2) {
        if (f) ExtAudioFileDispose(f);
        fail(error, @"file is too short");
        pthread_mutex_unlock(&sgControl);
        return NO;
    }
    if (!isfinite(positionSeconds) || positionSeconds < 0) positionSeconds = 0;
    if (durationSeconds > 0 && positionSeconds > durationSeconds)
        positionSeconds = durationSeconds;
    uint64_t startFrame = (uint64_t)llround(positionSeconds * rate);
    if (startFrame >= total) startFrame = total - 1;
    SGExternalPCMSession *s = calloc(1, sizeof *s);
    if (!s) {
        if (f) ExtAudioFileDispose(f);
        fail(error, @"not enough memory");
        pthread_mutex_unlock(&sgControl);
        return NO;
    }
    s->file = f;
    s->assetDecoder = !extOK;
    if (asset) s->asset = (__bridge_retained void *)asset;
    s->rate = rate;
    s->fileRate = source.mSampleRate;
    s->totalFrames = total;
    uint64_t lookahead = (uint64_t)llround(rate * kSGExternalPCMLookaheadSeconds);
    uint64_t maxLookahead = (uint64_t)SG_EXT_PCM_RING - 2u * SG_EXT_PCM_CHUNK;
    s->lookaheadFrames = MIN(MAX(lookahead, (uint64_t)2u * SG_EXT_PCM_CHUNK), maxLookahead);
    s->left = calloc(SG_EXT_PCM_RING, sizeof(float));
    s->right = calloc(SG_EXT_PCM_RING, sizeof(float));
    if (!s->left || !s->right) {
        free(s->left);
        free(s->right);
        releaseObjc(&s->asset);
        if (f) ExtAudioFileDispose(f);
        free(s);
        fail(error, @"not enough memory for the ring");
        pthread_mutex_unlock(&sgControl);
        return NO;
    }
    pthread_mutex_init(&s->lock, NULL);
    pthread_cond_init(&s->cond, NULL);
    atomic_store(&s->ringStart, startFrame);
    atomic_store(&s->ringEnd, startFrame);
    atomic_store(&s->readAt, startFrame);
    atomic_store(&s->rendered, startFrame);
    atomic_store(&s->seekTarget, startFrame);
    atomic_store(&s->seekSerial, 1);
    atomic_store(&s->rebaseFrame, startFrame);
    atomic_store(&s->rebaseSerial, 1);
    int err = pthread_create(&s->thread, NULL, sgExternalPCMWorker, s);
    if (err) {
        disposeSession(s);
        fail(error, @"could not start the decoder thread");
        pthread_mutex_unlock(&sgControl);
        return NO;
    }
    // Wait briefly for the first span so the handoff starts from the file rather than
    // leaving an audible gap of Spotify samples before the fade-in.
    struct timeval begin;
    gettimeofday(&begin, NULL);
    pthread_mutex_lock(&s->lock);
    while (!atomic_load(&s->firstReady) && !atomic_load(&s->failed) && !atomic_load(&s->eof)) {
        struct timeval now;
        gettimeofday(&now, NULL);
        double elapsed = (now.tv_sec - begin.tv_sec) + (now.tv_usec - begin.tv_usec) / 1e6;
        if (elapsed >= kSGExternalPCMStartWait) break;
        waitSeconds(&s->cond, &s->lock, 0.005);
    }
    BOOL ok = !atomic_load(&s->failed);
    pthread_mutex_unlock(&s->lock);
    if (!ok) {
        atomic_store(&s->stop, true);
        pthread_mutex_lock(&s->lock);
        pthread_cond_broadcast(&s->cond);
        pthread_mutex_unlock(&s->lock);
        disposeSession(s);
        fail(error, @"decode failed");
        pthread_mutex_unlock(&sgControl);
        return NO;
    }
    sgPreviousSelector = SGPlayerGetSourceSelector();
    atomic_store_explicit(&sgActive, s, memory_order_seq_cst);
    if (sgPreviousSelector != sgExternalSelector)
        SGPlayerSetSourceSelector(sgExternalSelector);
    SGPlayerSetSourceSelectorActive(YES);
    SGLog(@"external: PCM source started at %.2f s (%.0f Hz, %.1f s file, %.1f s output, %@)",
        startFrame / rate, source.mSampleRate, total / rate, rate,
        extOK ? @"ext audio" : @"asset reader");
    pthread_mutex_unlock(&sgControl);
    return YES;
}

void SGExternalPCMSeekTo(double positionSeconds) {
    pthread_mutex_lock(&sgControl);
    SGExternalPCMSession *s = atomic_load_explicit(&sgActive, memory_order_acquire);
    if (s && isfinite(positionSeconds) && positionSeconds >= 0) {
        uint64_t frame = (uint64_t)llround(positionSeconds * s->rate);
        if (frame >= s->totalFrames) frame = s->totalFrames - 1;
        pthread_mutex_lock(&s->lock);
        atomic_store(&s->seekTarget, frame);
        atomic_store_explicit(&s->ringStart, frame, memory_order_release);
        atomic_store_explicit(&s->ringEnd, frame, memory_order_release);
        atomic_store(&s->readAt, frame);
        atomic_store(&s->rendered, frame);
        atomic_store(&s->eof, false);
        atomic_store(&s->earlyEnd, false);
        atomic_store(&s->seekSerial, atomic_load(&s->seekSerial) + 1);
        atomic_store(&s->rebaseFrame, frame);
        atomic_store(&s->rebaseSerial, atomic_load(&s->rebaseSerial) + 1);
        pthread_cond_broadcast(&s->cond);
        pthread_mutex_unlock(&s->lock);
        SGPlayerInvalidateSource();
        SGLog(@"external: PCM source seeked to %.2f s", frame / s->rate);
    }
    pthread_mutex_unlock(&sgControl);
}

void SGExternalPCMStop(void) {
    pthread_mutex_lock(&sgControl);
    stopLocked();
    pthread_mutex_unlock(&sgControl);
}

BOOL SGExternalPCMActive(void) {
    return atomic_load_explicit(&sgActive, memory_order_acquire) != NULL;
}

BOOL SGExternalPCMFailed(void) {
    atomic_fetch_add_explicit(&sgReaders, 1, memory_order_seq_cst);
    SGExternalPCMSession *s = atomic_load_explicit(&sgActive, memory_order_seq_cst);
    BOOL failed = s && atomic_load_explicit(&s->failed, memory_order_acquire);
    atomic_fetch_sub_explicit(&sgReaders, 1, memory_order_seq_cst);
    return failed;
}

BOOL SGExternalPCMEndedEarly(void) {
    atomic_fetch_add_explicit(&sgReaders, 1, memory_order_seq_cst);
    SGExternalPCMSession *s = atomic_load_explicit(&sgActive, memory_order_seq_cst);
    BOOL early = s && atomic_load_explicit(&s->earlyEnd, memory_order_acquire);
    atomic_fetch_sub_explicit(&sgReaders, 1, memory_order_seq_cst);
    return early;
}

double SGExternalPCMPosition(void) {
    atomic_fetch_add_explicit(&sgReaders, 1, memory_order_seq_cst);
    SGExternalPCMSession *s = atomic_load_explicit(&sgActive, memory_order_seq_cst);
    double position = NAN;
    if (s) {
        uint64_t rendered = atomic_load_explicit(&s->rendered, memory_order_relaxed);
        if (isfinite(s->rate) && s->rate > 0) position = (double)rendered / s->rate;
    }
    atomic_fetch_sub_explicit(&sgReaders, 1, memory_order_seq_cst);
    return position;
}
