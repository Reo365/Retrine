#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>

// A diagnostic, not part of check.sh: it needs tone.flac (one second of tone.wav's
// sample[i] = min(i, 32000), encoded with `ffmpeg -c:a flac`). Measured 2026-12-29 on this
// Mac's AVFoundation stack: FLAC reads at odd offsets return exactly the requested sample —
// seeking is sample-trimmed, so the external FLAC and the EC-3 ladder share the same seek
// accuracy and their sync difference is pure pipeline latency (the play lead).
//
//     ffmpeg -y -i tone.wav -c:a flac tone.flac
//     clang -fobjc-arc -Itweak/Sources harness/external-audio/seek.m \
//         -framework AVFoundation -framework CoreMedia -o seek && ./seek <dir-with-tone.flac>

#define REQUIRE(test) do { if (!(test)) { \
    fprintf(stderr, "FAIL: %s\n", #test); return 1; \
} } while (0)

// tone.wav holds sample[i] = min(i, 32000), so the first decoded value at a read offset
// names the sample index AVFoundation actually starts from: the requested one (trimmed,
// like the EC-3 path) or the enclosing frame's start (quantized to the frame boundary).
static int32_t firstDecodedSample(NSString *path, double seconds, SInt64 *ptsOut) {
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
    NSError *error = nil;
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&error];
    if (!reader) { *ptsOut = -3; return -3; }
    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVLinearPCMBitDepthKey: @16,
        AVLinearPCMIsFloatKey: @NO,
        AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsNonInterleaved: @NO,
    };
    AVAssetReaderAudioMixOutput *pcm = [AVAssetReaderAudioMixOutput
        assetReaderAudioMixOutputWithAudioTracks:asset.tracks
        audioSettings:settings];
    reader.timeRange = CMTimeRangeMake(CMTimeMakeWithSeconds(seconds, 44100),
        CMTimeSubtract(asset.duration, CMTimeMakeWithSeconds(seconds, 44100)));
    [reader addOutput:pcm];
    if (![reader startReading]) { *ptsOut = -4; return -4; }
    CMSampleBufferRef sample = [pcm copyNextSampleBuffer];
    if (!sample) { *ptsOut = -5; return -5; }
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
    *ptsOut = (SInt64)(CMTimeGetSeconds(pts) * 44100.0 + 0.5);
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    int16_t head[4] = {0};
    CMBlockBufferCopyDataBytes(block, 0, sizeof(head), head);
    CMSampleBufferInvalidate(sample);
    CFRelease(sample);
    [reader cancelReading];
    return head[0];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        REQUIRE(argc >= 2);
        NSString *dir = [NSString stringWithUTF8String:argv[1]];
        NSString *name = argc > 2 ? [NSString stringWithUTF8String:argv[2]] : @"tone.flac";
        NSString *real = [dir stringByAppendingPathComponent:name];
        NSData *flac = [NSData dataWithContentsOfFile:real];
        REQUIRE(flac.length > 100);

        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:real] options:nil];
        printf("%s: duration %.3f s, tracks %lu\n",
            name.UTF8String, CMTimeGetSeconds(asset.duration), (unsigned long)asset.tracks.count);

        for (double seconds = 0.2; seconds <= 0.8001; seconds += 0.1) {
            SInt64 pts = 0;
            int32_t value = firstDecodedSample(real, seconds, &pts);
            SInt64 want = (SInt64)(seconds * 44100.0 + 0.5);
            SInt64 frameStart = (want / 4096) * 4096;
            printf("read @%.1fs: first sample %d at pts %lld (trimmed %lld, frame-start %lld)%s\n",
                seconds, value, (long long)pts, (long long)want, (long long)frameStart,
                value == want ? " [TRIMMED]" : (value == frameStart ? " [FRAME-START]" : " [??]"));
        }
    }
    return 0;
}
