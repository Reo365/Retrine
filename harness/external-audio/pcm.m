#import <Foundation/Foundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import "Shared/Player/SpeedPitch.h"
#import "Shared/ExternalAudio/SGExternalPCM.h"

// Harness stubs for the Player selector API SGExternalPCM installs into.
static SGPlayerSourceSelector gSelector;
static uint64_t gEpoch = 1;
static BOOL gActive;
static void fakePrevious(AudioUnit o, uint64_t e, double s, double r, UInt32 f, AudioBufferList *d) {}
SGPlayerSourceSelector SGPlayerGetSourceSelector(void) { return gSelector; }
void SGPlayerSetSourceSelector(SGPlayerSourceSelector selector) {
    gEpoch++;
    gSelector = selector;
    gActive = selector != NULL;
}
void SGPlayerSetSourceSelectorActive(BOOL active) { gActive = active; }
void SGPlayerInvalidateSource(void) { gEpoch++; }
uint64_t SGPlayerSourceEpoch(void) { return gEpoch; }
void SGLogRemember(NSString *line) { (void)line; }

#define REQUIRE(test) do { if (!(test)) { \
    fprintf(stderr, "FAIL: %s (line %d)\n", #test, __LINE__); return 1; \
} } while (0)

#define SENTINEL (-0.75f)

static BOOL writeWav(NSString *path, int channels, uint32_t frames, uint32_t declaredFrames) {
    NSMutableData *data = [NSMutableData data];
    uint32_t rate = 16000, dataBytes = declaredFrames * channels * 2;
    uint32_t riffSize = 36 + declaredFrames * channels * 2;
    [data appendBytes:"RIFF" length:4];
    [data appendBytes:&riffSize length:4];
    [data appendBytes:"WAVEfmt " length:8];
    uint32_t fmtSize = 16, byteRate = rate * channels * 2, blockAlign = channels * 2, dataSize = dataBytes;
    uint16_t format = 1, ch = channels, bits = 16;
    [data appendBytes:&fmtSize length:4];
    [data appendBytes:&format length:2];
    [data appendBytes:&ch length:2];
    [data appendBytes:&rate length:4];
    [data appendBytes:&byteRate length:4];
    [data appendBytes:&blockAlign length:2];
    [data appendBytes:&bits length:2];
    [data appendBytes:"data" length:4];
    [data appendBytes:&dataSize length:4];
    for (uint32_t i = 0; i < frames; i++) {
        int16_t l = (int16_t)(i & 0x7FFF), r = (int16_t)-(int16_t)(i & 0x7FFF);
        for (int c = 0; c < channels; c++) {
            int16_t sample = c == 0 ? l : c == 1 ? r : 0;
            [data appendBytes:&sample length:2];
        }
    }
    return [data writeToFile:path atomically:YES];
}

static void render(SGPlayerSourceSelector selector, AudioUnit output, uint64_t epoch,
                   double sourceFrame, double rate, UInt32 frames,
                   float *left, float *right) {
    for (UInt32 i = 0; i < frames; i++) left[i] = right[i] = SENTINEL;
    struct { AudioBufferList list; AudioBuffer second; } buffers = {
        {2, {{1, frames * 4, left}}}, {1, frames * 4, right}
    };
    selector(output, epoch, sourceFrame, rate, frames, &buffers.list);
}

int main(void) {
    @autoreleasepool {
        NSString *dir = NSTemporaryDirectory();
        NSString *wav = [dir stringByAppendingPathComponent:@"sg-pcm-tone.wav"];
        NSString *mono = [dir stringByAppendingPathComponent:@"sg-pcm-mono.wav"];
        NSString *multi = [dir stringByAppendingPathComponent:@"sg-pcm-six.wav"];
        REQUIRE(writeWav(wav, 2, 16000, 16000));
        REQUIRE(writeWav(mono, 1, 4000, 4000));
        REQUIRE(writeWav(multi, 6, 8000, 8000));

        NSString *reason = nil;
        REQUIRE(SGExternalPCMCanPlay([NSURL fileURLWithPath:wav], &reason));
        reason = nil;
        REQUIRE(!SGExternalPCMCanPlay([NSURL fileURLWithPath:@"/nonexistent/sg-pcm.wav"], &reason));
        REQUIRE(reason.length > 0);
        REQUIRE(SGExternalPCMPosition() != SGExternalPCMPosition());  // NAN inactive

        // A previous selector is restored on stop.
        SGPlayerSetSourceSelector(fakePrevious);
        REQUIRE(gSelector == fakePrevious);
        NSString *error = nil;
        REQUIRE(SGExternalPCMStart([NSURL fileURLWithPath:wav], 0.25, 16000, 1.0, 1.0, &error));
        REQUIRE(SGExternalPCMActive());
        REQUIRE(gSelector != NULL && gSelector != fakePrevious && gActive);
        double p = SGExternalPCMPosition();
        REQUIRE(isfinite(p) && fabs(p - 0.25) < 0.1);

        // Contiguous source frames read the file frames anchored at the start position,
        // crossfading in over the first 30 ms, then sample-accurate.
        float l[256], r[256];
        uint64_t source = 0;
        for (int i = 0; i < 8; i++) {
            render(gSelector, (AudioUnit)(uintptr_t)1, gEpoch, (double)source, 16000, 256, l, r);
            source += 256;
        }
        // Chunk 7 starts at file frame 4000 + 1792, past the 480-frame fade.
        // WAV is 'other' format, so it gets the 0.7 format gain.
        float wantL = (float)(4000 + 1792) / 32768.0f * 0.7f;
        REQUIRE(fabsf(l[0] - wantL) < 1.5f / 32768.0f);
        REQUIRE(fabsf(r[0] + wantL) < 1.5f / 32768.0f);

        // A wrong output rate leaves Spotify's own samples untouched.
        render(gSelector, (AudioUnit)(uintptr_t)2, gEpoch, (double)source, 44100, 256, l, r);
        REQUIRE(l[0] == SENTINEL && r[0] == SENTINEL);
        source += 256;

        // Seek: ring resets at the new position and playback rebases there.
        SGExternalPCMSeekTo(0.5);
        usleep(200000);
        for (int i = 0; i < 8; i++) {
            render(gSelector, (AudioUnit)(uintptr_t)1, gEpoch, (double)source, 16000, 256, l, r);
            source += 256;
        }
        wantL = (float)(8000 + 1792) / 32768.0f * 0.7f;
        REQUIRE(fabsf(l[0] - wantL) < 1.5f / 32768.0f);
        REQUIRE(fabsf(r[0] + wantL) < 1.5f / 32768.0f);
        p = SGExternalPCMPosition();
        REQUIRE(isfinite(p) && fabs(p - (8000 + 2048) / 16000.0) < 0.05);

        // An epoch change and a source-frame jump re-anchor to the frames arriving now
        // without jumping the file: it continues from where it was, fading back in.
        uint64_t nextFile = 8000 + 2048;
        SGPlayerInvalidateSource();
        source += 320;
        for (int i = 0; i < 8; i++) {
            render(gSelector, (AudioUnit)(uintptr_t)1, gEpoch, (double)source, 16000, 256, l, r);
            source += 256;
        }
        wantL = (float)(nextFile + 1792) / 32768.0f * 0.7f;
        REQUIRE(fabsf(l[0] - wantL) < 1.5f / 32768.0f);

        // Stopping restores the previous selector and releases the session.
        SGExternalPCMStop();
        REQUIRE(!SGExternalPCMActive());
        REQUIRE(gSelector == fakePrevious);
        REQUIRE(SGExternalPCMPosition() != SGExternalPCMPosition());

        // A multichannel file ExtAudioFile will not treat as stereo decodes through the
        // AVAssetReader fallback and downmixes to stereo for the chain.
        error = nil;
        REQUIRE(SGExternalPCMCanPlay([NSURL fileURLWithPath:multi], &reason));
        REQUIRE(SGExternalPCMStart([NSURL fileURLWithPath:multi], 0.0, 16000, 0.5, 1.0, &error));
        REQUIRE(SGExternalPCMActive());
        // The AVAssetReader path opens asynchronously; the selector fades in once its ring fills.
        usleep(200000);
        source = 0;
        for (int i = 0; i < 8; i++) {
            render(gSelector, (AudioUnit)(uintptr_t)1, gEpoch, (double)source, 16000, 256, l, r);
            source += 256;
        }
        REQUIRE(isfinite(l[0]) && l[0] != SENTINEL && isfinite(r[0]) && r[0] != SENTINEL);
        SGExternalPCMSeekTo(0.25);
        usleep(200000);
        for (int i = 0; i < 8; i++) {
            render(gSelector, (AudioUnit)(uintptr_t)1, gEpoch, (double)source, 16000, 256, l, r);
            source += 256;
        }
        REQUIRE(isfinite(l[0]) && l[0] != SENTINEL && isfinite(r[0]) && r[0] != SENTINEL);
        p = SGExternalPCMPosition();
        REQUIRE(isfinite(p) && p > 0.25 && p < 0.5);
        SGExternalPCMStop();
        REQUIRE(!SGExternalPCMActive());

        // A mono file is downmixed to stereo by the asset reader rather than refused.
        reason = nil;
        REQUIRE(SGExternalPCMCanPlay([NSURL fileURLWithPath:mono], &reason));
        error = nil;
        REQUIRE(SGExternalPCMStart([NSURL fileURLWithPath:mono], 0.0, 16000, 0.25, 1.0, &error));
        REQUIRE(SGExternalPCMActive());
        SGExternalPCMStop();
        REQUIRE(!SGExternalPCMActive());

        [NSFileManager.defaultManager removeItemAtPath:wav error:nil];
        [NSFileManager.defaultManager removeItemAtPath:mono error:nil];
        [NSFileManager.defaultManager removeItemAtPath:multi error:nil];
        printf("external-audio pcm: ok\n");
    }
    return 0;
}
