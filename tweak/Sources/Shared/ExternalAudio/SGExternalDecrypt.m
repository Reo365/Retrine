#import "SGExternalDecrypt.h"
#import <CommonCrypto/CommonCrypto.h>

// The container the server muxes is nonconformant in ways the playback stack cannot absorb
// (the same ones Sphere papers over with ffmpeg's genpts/igndts flags): trun carries no
// sample sizes (tfhd's default of 12 bytes is wrong), every tfdt is 0, and the encrypted
// fragments point at the encrypted sample entry. This repairs all of it in one pass and
// returns the plain file AVPlayer plays.

typedef struct {
    const uint8_t *bytes;
    NSUInteger length;
    NSUInteger offset;
} SGWalk;

static BOOL SGBoxNext(SGWalk *walk, uint32_t *size, const uint8_t **type, NSUInteger *offset) {
    if (walk->offset + 8 > walk->length) return NO;
    const uint8_t *p = walk->bytes + walk->offset;
    *size = (uint32_t)((p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3]);
    *type = p + 4;
    *offset = walk->offset;
    if (*size == 0) *size = (uint32_t)(walk->length - walk->offset);
    if (*size < 8 || walk->offset + *size > walk->length) return NO;
    walk->offset += *size;
    return YES;
}

static BOOL SGBoxIs(const uint8_t *type, const char *name) {
    return type[0] == (uint8_t)name[0] && type[1] == (uint8_t)name[1] &&
           type[2] == (uint8_t)name[2] && type[3] == (uint8_t)name[3];
}

static BOOL SGFindSibling(SGWalk walk, const char *name, uint32_t *size, NSUInteger *offset) {
    uint32_t bs; const uint8_t *bt; NSUInteger bo;
    while (SGBoxNext(&walk, &bs, &bt, &bo)) {
        if (SGBoxIs(bt, name)) { *size = bs; *offset = bo; return YES; }
    }
    return NO;
}

static BOOL SGDeepFind(const uint8_t *bytes, NSUInteger start, NSUInteger end, const char *name,
                       uint32_t *size, NSUInteger *offset) {
    SGWalk walk = { bytes, end, start };
    uint32_t bs; const uint8_t *bt; NSUInteger bo;
    while (SGBoxNext(&walk, &bs, &bt, &bo)) {
        if (SGBoxIs(bt, name)) { *size = bs; *offset = bo; return YES; }
        if (SGBoxIs(bt, "moov") || SGBoxIs(bt, "trak") || SGBoxIs(bt, "mdia") ||
            SGBoxIs(bt, "minf") || SGBoxIs(bt, "stbl")) {
            if (SGDeepFind(bytes, bo + 8, bo + bs, name, size, offset)) return YES;
        }
    }
    return NO;
}

static BOOL SGFail(NSError **error, NSInteger code, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"SGExternalAudio" code:code userInfo:
        @{NSLocalizedDescriptionKey: message}];
    return NO;
}

// The keystream for one sample: counter blocks (hi = iv0 + n, lo = j). One ECB call over the
// counter blocks yields everything the frame XORs with.
static BOOL SGKeystream(const uint8_t *key, uint64_t highHalf, uint32_t frameSize,
                        NSMutableData *out, NSError **error) {
    uint32_t blocks = (frameSize + 15) / 16;
    NSMutableData *counters = [NSMutableData dataWithCapacity:(NSUInteger)blocks * 16];
    for (uint32_t j = 0; j < blocks; j++) {
        uint8_t block[16];
        for (int i = 0; i < 8; i++) block[i] = (uint8_t)(highHalf >> (56 - 8 * i));
        for (int i = 0; i < 8; i++) block[8 + i] = (uint8_t)(j >> (56 - 8 * i));
        [counters appendBytes:block length:16];
    }
    [out setLength:frameSize];
    size_t moved = 0;
    CCCryptorStatus status = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, key,
        kCCKeySizeAES128, NULL, counters.bytes, counters.length, out.mutableBytes,
        out.length, &moved);
    if (status != kCCSuccess || moved < frameSize) {
        if (error) *error = [NSError errorWithDomain:@"SGExternalAudio" code:1 userInfo:
            @{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"keystream failed (%d)", status]}];
        return NO;
    }
    return YES;
}

NSData *SGExternalDecryptCENC(NSData *sealed, NSString *keyHex, NSError **error) {
    if (error) *error = nil;
    if (keyHex.length < 32) {
        SGFail(error, 2, @"the key is shorter than 32 hex digits");
        return nil;
    }
    uint8_t key[kCCKeySizeAES128];
    const char *hex = keyHex.UTF8String;
    for (int i = 0; i < kCCKeySizeAES128; i++) {
        unsigned int b = 0;
        if (sscanf(hex + 2 * i, "%2x", &b) != 1) {
            SGFail(error, 2, @"the key is not hex");
            return nil;
        }
        key[i] = (uint8_t)b;
    }

    NSMutableData *buffer = [sealed mutableCopy];
    uint8_t *bytes = buffer.mutableBytes;
    NSUInteger length = buffer.length;
    SGWalk top = { bytes, length, 0 };

    uint32_t moovSize; NSUInteger moovOff;
    if (!SGFindSibling(top, "moov", &moovSize, &moovOff)) {
        SGFail(error, 3, @"the file has no moov");
        return nil;
    }
    uint32_t stsdSize; NSUInteger stsdOff;
    if (!SGDeepFind(bytes, moovOff + 8, moovOff + moovSize, "stsd", &stsdSize, &stsdOff)) {
        SGFail(error, 3, @"the file has no stsd");
        return nil;
    }
    // Entry 2 is the plain codec entry the muxer ships beside the encrypted one; its fourcc
    // is what decrypted fragments must point at.
    NSUInteger entry1Off = stsdOff + 16;
    uint32_t entry1Size = (uint32_t)((bytes[entry1Off] << 24) | (bytes[entry1Off+1] << 16) |
                                     (bytes[entry1Off+2] << 8) | bytes[entry1Off+3]);
    NSUInteger entry2Off = entry1Off + entry1Size;
    if (entry2Off + 12 > length) {
        SGFail(error, 3, @"stsd has one entry");
        return nil;
    }
    // The encrypted entry (stsd entry 1) stays: the fragments reference the plain entry 2,
    // and AVFoundation parses the track from the fragments as they are.
    // The default frame duration lives in trex (mvex); the muxer's real EC-3 frames carry it.
    uint32_t trexSize; NSUInteger trexOff;
    uint32_t frameDuration = 1536;
    if (SGDeepFind(bytes, moovOff + 8, moovOff + moovSize, "trex", &trexSize, &trexOff) &&
        trexSize >= 8 + 24 + 4 + 4) {
        // trex: version/flags(4) track_id(4) default_sample_description_index(4)
        //       default_sample_duration(4) ...
        frameDuration = (uint32_t)((bytes[trexOff+8+12] << 24) | (bytes[trexOff+8+13] << 16) |
                                   (bytes[trexOff+8+14] << 8) | bytes[trexOff+8+15]);
        if (!frameDuration) frameDuration = 1536;
    }

    NSMutableData *out = [NSMutableData dataWithCapacity:length];
    SGWalk walk = { bytes, length, 0 };
    uint64_t decodeTime = 0;
    uint32_t frames = 0;
    BOOL anyEncrypted = NO;

    uint32_t boxSize; const uint8_t *boxType; NSUInteger boxOff;
    while (SGBoxNext(&walk, &boxSize, &boxType, &boxOff)) {
        if (SGBoxIs(boxType, "sidx")) continue;  // indexes the old offsets; AVFoundation rewalks
        if (!SGBoxIs(boxType, "moof")) {
            [out appendBytes:bytes + boxOff length:boxSize];
            continue;
        }
        // mdat must follow the moof
        uint32_t mdatSize; const uint8_t *mdatType; NSUInteger mdatOff;
        if (!SGBoxNext(&walk, &mdatSize, &mdatType, &mdatOff) || !SGBoxIs(mdatType, "mdat")) {
            SGFail(error, 4, @"a moof without its mdat");
            return nil;
        }
        uint32_t trafSize; NSUInteger trafOff;
        if (!SGFindSibling((SGWalk){ bytes, boxOff + boxSize, boxOff + 8 }, "traf", &trafSize, &trafOff)) {
            SGFail(error, 4, @"a moof without a traf");
            return nil;
        }
        SGWalk traf = { bytes, trafOff + trafSize, trafOff + 8 };
        uint32_t tfhdSize; NSUInteger tfhdOff;
        uint32_t trunSize; NSUInteger trunOff;
        uint32_t sencSize; NSUInteger sencOff;
        uint32_t tfdtSize; NSUInteger tfdtOff;
        BOOL hasTfhd = SGFindSibling(traf, "tfhd", &tfhdSize, &tfhdOff);
        BOOL hasTrun = SGFindSibling(traf, "trun", &trunSize, &trunOff);
        BOOL hasSenc = SGFindSibling(traf, "senc", &sencSize, &sencOff);
        BOOL hasTfdt = SGFindSibling(traf, "tfdt", &tfdtSize, &tfdtOff);
        if (!hasTfhd || !hasTrun) {
            SGFail(error, 4, @"a traf without tfhd/trun");
            return nil;
        }
        uint32_t trFlags = (uint32_t)((bytes[trunOff+8] << 24) | (bytes[trunOff+9] << 16) |
                                      (bytes[trunOff+10] << 8) | bytes[trunOff+11]);
        uint32_t trCount = (uint32_t)((bytes[trunOff+12] << 24) | (bytes[trunOff+13] << 16) |
                                      (bytes[trunOff+14] << 8) | bytes[trunOff+15]);
        int32_t dataOffset = 0;
        if (trFlags & 1)
            dataOffset = (int32_t)((bytes[trunOff+16] << 24) | (bytes[trunOff+17] << 16) |
                                   (bytes[trunOff+18] << 8) | bytes[trunOff+19]);
        NSUInteger dataStart = boxOff + dataOffset;
        NSUInteger dataLen = (mdatOff + mdatSize) - dataStart;

        // sizes: from the decrypted headers when the fragment is encrypted, else a scan
        NSMutableArray *sizes = [NSMutableArray arrayWithCapacity:trCount];
        if (hasSenc) {
            anyEncrypted = YES;
            uint32_t sencFlags = (uint32_t)((bytes[sencOff+8] << 24) | (bytes[sencOff+9] << 16) |
                                            (bytes[sencOff+10] << 8) | bytes[sencOff+11]);
            uint32_t sencCount = (uint32_t)((bytes[sencOff+12] << 24) | (bytes[sencOff+13] << 16) |
                                            (bytes[sencOff+14] << 8) | bytes[sencOff+15]);
            if (sencCount != trCount || (sencFlags & 2)) {
                SGFail(error, 5, @"senc does not describe plain full-sample encryption");
                return nil;
            }
            uint64_t iv0 = 0;
            for (int i = 0; i < 8; i++) iv0 = (iv0 << 8) | bytes[sencOff+16+i];
            NSUInteger pos = 0;
            for (uint32_t n = 0; n < trCount; n++) {
                NSMutableData *ks = [NSMutableData data];
                if (!SGKeystream(key, iv0 + n, 4096, ks, error)) return nil;
                const uint8_t *ksBytes = ks.bytes;
                uint8_t *frame = bytes + dataStart + pos;
                uint8_t head[16];
                for (int j = 0; j < 16; j++) head[j] = frame[j] ^ ksBytes[j];
                if (head[0] != 0x0b || head[1] != 0x77) {
                    SGFail(error, 6, [NSString stringWithFormat:
                        @"frame %u did not decrypt to EC-3", n]);
                    return nil;
                }
                uint32_t size = (uint32_t)(((((head[2] & 0x07) << 8) | head[3]) + 1) * 2);
                if (pos + size > dataLen) {
                    SGFail(error, 6, @"a frame overruns its fragment");
                    return nil;
                }
                for (uint32_t j = 0; j < size; j++) frame[j] ^= ksBytes[j];
                [sizes addObject:@(size)];
                pos += size;
            }
            if (pos != dataLen) {
                SGFail(error, 6, @"the frames do not cover the fragment");
                return nil;
            }
        } else {
            // plain fragment: scan the EC-3 frames for the real sizes
            NSUInteger p = dataStart, found = NSNotFound;
            for (NSUInteger i = dataStart; i + 2 <= dataStart + dataLen; i++) {
                if (bytes[i] == 0x0b && bytes[i+1] == 0x77) { found = i; break; }
            }
            if (found == NSNotFound) {
                SGFail(error, 6, @"a plain fragment without EC-3 frames");
                return nil;
            }
            NSUInteger pos = found - dataStart;
            while (pos + 4 <= dataLen) {
                if (bytes[dataStart+pos] != 0x0b || bytes[dataStart+pos+1] != 0x77) break;
                uint32_t size = (uint32_t)(((((bytes[dataStart+pos+2] & 0x07) << 8) |
                                            bytes[dataStart+pos+3]) + 1) * 2);
                [sizes addObject:@(size)];
                pos += size;
            }
            if (sizes.count != trCount || pos != dataLen) {
                SGFail(error, 6, @"a plain fragment's frames do not cover it");
                return nil;
            }
        }
        frames += trCount;

        // rebuild: moof header (mfhd) + new traf (no senc/saiz/saio, fixed trun/tfhd/tfdt)
        uint32_t removed = 0;
        SGWalk children = { bytes, trafOff + trafSize, trafOff + 8 };
        uint32_t cs; const uint8_t *ct; NSUInteger co;
        while (SGBoxNext(&children, &cs, &ct, &co)) {
            if (SGBoxIs(ct, "senc") || SGBoxIs(ct, "saiz") || SGBoxIs(ct, "saio"))
                removed += cs;
        }
        uint32_t trunNewSize = trunSize + 4 * trCount;
        uint32_t trafNewPayload = (trafSize - 8) - removed + 4 * trCount;
        uint32_t moofHeaderSize = (uint32_t)(trafOff - boxOff);  // moof box + mfhd
        uint32_t newMoofSize = moofHeaderSize + 8 + trafNewPayload;

        NSMutableData *newMoof = [NSMutableData dataWithCapacity:newMoofSize];
        [newMoof appendBytes:bytes + boxOff length:moofHeaderSize];
        uint8_t trafHeader[8] = { (uint8_t)((trafNewPayload + 8) >> 24),
                                  (uint8_t)((trafNewPayload + 8) >> 16),
                                  (uint8_t)((trafNewPayload + 8) >> 8),
                                  (uint8_t)(trafNewPayload + 8), 't', 'r', 'a', 'f' };
        [newMoof appendBytes:trafHeader length:8];
        SGWalk rebuild = { bytes, trafOff + trafSize, trafOff + 8 };
        uint32_t rbSize; const uint8_t *rbType; NSUInteger rbOff;
        while (SGBoxNext(&rebuild, &rbSize, &rbType, &rbOff)) {
            if (SGBoxIs(rbType, "senc") || SGBoxIs(rbType, "saiz") || SGBoxIs(rbType, "saio"))
                continue;
            if (SGBoxIs(rbType, "trun")) {
                NSMutableData *trun = [NSMutableData dataWithCapacity:trunNewSize];
                uint8_t header[8] = { (uint8_t)(trunNewSize >> 24), (uint8_t)(trunNewSize >> 16),
                                      (uint8_t)(trunNewSize >> 8), (uint8_t)trunNewSize,
                                      't', 'r', 'u', 'n' };
                [trun appendBytes:header length:8];
                uint8_t flags[4] = { bytes[trunOff+8], bytes[trunOff+9], (uint8_t)(bytes[trunOff+10] | 0x02),
                                     bytes[trunOff+11] };
                [trun appendBytes:flags length:4];
                [trun appendBytes:bytes + trunOff + 12 length:4];  // sample count
                if (trFlags & 1) {
                    // data_offset is moof-relative: the mdat payload starts after the new
                    // moof box plus the mdat box's own 8-byte header
                    uint32_t newDo = newMoofSize + 8;
                    uint8_t off8[4] = { (uint8_t)(newDo >> 24), (uint8_t)(newDo >> 16),
                                        (uint8_t)(newDo >> 8), (uint8_t)newDo };
                    [trun appendBytes:off8 length:4];
                }
                [trun appendBytes:bytes + trunOff + 20 length:trunSize - 20];  // per-sample fields
                for (uint32_t n = 0; n < trCount; n++) {
                    uint32_t size = (uint32_t)[sizes[n] unsignedIntValue];
                    uint8_t sz[4] = { (uint8_t)(size >> 24), (uint8_t)(size >> 16),
                                      (uint8_t)(size >> 8), (uint8_t)size };
                    [trun appendBytes:sz length:4];
                }
                [newMoof appendData:trun];
                continue;
            }
            if (SGBoxIs(rbType, "tfhd")) {
                NSMutableData *tfhd = [NSMutableData dataWithCapacity:rbSize];
                [tfhd appendBytes:bytes + rbOff length:rbSize];
                uint8_t *tp = tfhd.mutableBytes;
                uint32_t f = (uint32_t)((tp[8] << 24) | (tp[9] << 16) | (tp[10] << 8) | tp[11]);
                if (hasSenc && (f & 2) && !(f & 1)) {
                    // the data is clear now: point at the plain sample entry
                    tp[16] = 0; tp[17] = 0; tp[18] = 0; tp[19] = 2;
                }
                [newMoof appendData:tfhd];
                continue;
            }
            if (SGBoxIs(rbType, "tfdt")) {
                NSMutableData *tfdt = [NSMutableData dataWithCapacity:rbSize];
                [tfdt appendBytes:bytes + rbOff length:rbSize];
                uint8_t *dp = tfdt.mutableBytes;
                if (dp[8] == 1) {
                    for (int i = 0; i < 8; i++) dp[12+i] = (uint8_t)(decodeTime >> (56 - 8*i));
                } else {
                    uint32_t t32 = decodeTime > 0xffffffff ? 0xffffffff : (uint32_t)decodeTime;
                    dp[12] = (uint8_t)(t32 >> 24); dp[13] = (uint8_t)(t32 >> 16);
                    dp[14] = (uint8_t)(t32 >> 8); dp[15] = (uint8_t)t32;
                }
                [newMoof appendData:tfdt];
                continue;
            }
            [newMoof appendBytes:bytes + rbOff length:rbSize];
        }
        uint8_t moofSize8[4] = { (uint8_t)(newMoofSize >> 24), (uint8_t)(newMoofSize >> 16),
                                 (uint8_t)(newMoofSize >> 8), (uint8_t)newMoofSize };
        [newMoof replaceBytesInRange:NSMakeRange(0, 4) withBytes:moofSize8];
        [out appendData:newMoof];
        uint8_t mdatHeader[8] = { (uint8_t)(((dataLen + 8) >> 24) & 0xff),
                                  (uint8_t)(((dataLen + 8) >> 16) & 0xff),
                                  (uint8_t)(((dataLen + 8) >> 8) & 0xff),
                                  (uint8_t)((dataLen + 8) & 0xff), 'm', 'd', 'a', 't' };
        [out appendBytes:mdatHeader length:8];
        [out appendBytes:bytes + dataStart length:dataLen];
        decodeTime += (uint64_t)trCount * frameDuration;
    }
    if (!anyEncrypted) {
        // nothing was sealed; the caller plays the original bytes
        return sealed;
    }
    if (error) *error = nil;
    return [out copy];
}
