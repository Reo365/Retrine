#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// The Geeked CENC containers need three repairs before AVFoundation plays them: the samples
// decrypted with the server's key (cenc-aes-ctr, per-sample IVs that increment in the high
// 64 bits), the trun sample sizes and decode times the muxer wrote as garbage rebuilt from
// the decrypted frames, and the encrypted fragments repointed at the plain sample entry.
// Works on the file bytes in memory; a few tens of milliseconds for a five-minute song.
NSData *SGExternalDecryptCENC(NSData *sealed, NSString *keyHex, NSError **error);

NS_ASSUME_NONNULL_END
