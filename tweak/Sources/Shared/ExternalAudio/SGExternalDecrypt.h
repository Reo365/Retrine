#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The Geeked CENC containers need three repairs before AVFoundation plays them: the samples
// decrypted with the server's key (cenc-aes-ctr, per-sample IVs), the trun sample sizes and
// decode times the muxer wrote as garbage rebuilt from the decrypted frames, and the encrypted
// fragments repointed at the plain sample entry. The Atmos ladder ships EC-3 frames whose
// headers carry their own sizes; the lossless ladders ship FLAC frames, which are validated by
// their header sync and CRC-8 and sized from the muxer's declared sample sizes or their CRC-16
// footers. Some ladders seal the only sample entry and name the original codec in its frma;
// that entry is converted to the plain one, with dfLa synthesized from the frame headers when
// the muxer left it out. FLAC output ships as a native FLAC stream whose STREAMINFO is what
// the frame headers say — the walker's own sample count, and the frame rate when the headers
// declare one; the container's dfLa fills only what the frames leave open, and
// `referenceDuration` (the track's known length in seconds; 0 skips) relabels the rate only
// for that open case, over the walked sample count. Builds a clear copy of the downloaded
// fragmented MP4 for AVFoundation.
NSData *SGExternalDecryptCENC(NSData *sealed, NSString *keyHex, double referenceDuration,
                              NSError **error);

NS_ASSUME_NONNULL_END
