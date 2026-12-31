// The external file as a PCM source inside Spotify's own render chain.
//
// ExternalAudio normally plays its file on a separate AVPlayer while Spotify's mixer is
// muted, which keeps the file away from everything the mod puts on Spotify's sound. When
// this source is active instead, the file's frames replace the mixer's output at Spotify's
// source-selector point: Sing/Karaoke/Stage, SpeedPitch, Audio Effects, Music Haptics and
// the visualizer all see the external file as if Spotify had decoded it.
//
// The worker decodes from the cached file into a bounded ring; the render callback only
// copies from the ring at the frame Spotify is playing. A span the ring does not hold yet
// is left untouched, so Spotify's own sound covers a seek or a decode gap.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Whether the file can be decoded to stereo Float32 for the chain. Off the render thread.
BOOL SGExternalPCMCanPlay(NSURL *file, NSString *_Nullable *_Nullable reason);
// Start replacing Spotify's source with `file` from `positionSeconds`. `rate` is the music
// output's client rate (SGPlayerMusicClientFormat). `volume` is the output volume gain
// applied to the file (1.0 = unity, clamped 0..1). Active only while Spotify's output is
// wired to the chain. Stops any previous source first. Returns NO with a reason when the
// file cannot be decoded or the output is not ready.
BOOL SGExternalPCMStart(NSURL *file, double positionSeconds, double rate,
                        double durationSeconds, double volume,
                        NSString *_Nullable *_Nullable error);
// Re-anchor the file at a new track position (a seek, a skip or a restart).
void SGExternalPCMSeekTo(double positionSeconds);
// Stop replacing and release the decoder; Spotify's own sound plays again.
void SGExternalPCMStop(void);
// Whether a source is currently replacing the chain output.
BOOL SGExternalPCMActive(void);
// A decode failure or a file that ended before its declared length. Poll off the render thread.
BOOL SGExternalPCMFailed(void);
BOOL SGExternalPCMEndedEarly(void);
// Seconds of the file handed to the chain so far (NAN when inactive). Poll off the render thread.
double SGExternalPCMPosition(void);

NS_ASSUME_NONNULL_END
