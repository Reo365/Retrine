#import "SGExternalDecrypt.h"
#import <CommonCrypto/CommonCrypto.h>
#import <stdlib.h>
#import <string.h>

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
    if (walk->offset > walk->length || walk->length - walk->offset < 8) return NO;
    const uint8_t *p = walk->bytes + walk->offset;
    *size = (uint32_t)((p[0] << 24) | (p[1] << 16) | (p[2] << 8) | p[3]);
    *type = p + 4;
    *offset = walk->offset;
    if (*size == 0) *size = (uint32_t)(walk->length - walk->offset);
    if (*size < 8 || *size > walk->length - walk->offset) return NO;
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
            SGBoxIs(bt, "minf") || SGBoxIs(bt, "stbl") || SGBoxIs(bt, "mvex")) {
            if (SGDeepFind(bytes, bo + 8, bo + bs, name, size, offset)) return YES;
        }
    }
    return NO;
}

// Finds a box at any depth under `start` (used to reach tenc through enca/sinf/schi).
static BOOL SGFindNested(const uint8_t *bytes, NSUInteger start, NSUInteger end, const char *name,
                         uint32_t *size, NSUInteger *offset, int depth) {
    SGWalk walk = { bytes, end, start };
    uint32_t bs; const uint8_t *bt; NSUInteger bo;
    while (SGBoxNext(&walk, &bs, &bt, &bo)) {
        if (SGBoxIs(bt, name)) { *size = bs; *offset = bo; return YES; }
        if (depth > 0 && SGFindNested(bytes, bo + 8, bo + bs, name, size, offset, depth - 1))
            return YES;
    }
    return NO;
}

// A sample entry's children (frma, sinf, dfLa) start after the fixed audio fields, 36 bytes
// in; muxers that also skip those fields leave them right at the top, so try both.
static BOOL SGEntryFind(const uint8_t *bytes, NSUInteger entryOff, NSUInteger entryEnd,
                        const char *name, uint32_t *size, NSUInteger *offset, int depth) {
    if (entryOff + 36 <= entryEnd &&
        SGFindNested(bytes, entryOff + 36, entryEnd, name, size, offset, depth)) return YES;
    return SGFindNested(bytes, entryOff + 8, entryEnd, name, size, offset, depth);
}

static uint32_t SGReadU32(const uint8_t *bytes, NSUInteger offset) {
    return ((uint32_t)bytes[offset] << 24) | ((uint32_t)bytes[offset+1] << 16) |
           ((uint32_t)bytes[offset+2] << 8) | bytes[offset+3];
}

static uint64_t SGReadU64(const uint8_t *bytes, NSUInteger offset) {
    return ((uint64_t)SGReadU32(bytes, offset) << 32) | SGReadU32(bytes, offset + 4);
}

static void SGAppendU32(NSMutableData *data, uint32_t value) {
    uint8_t bytes[4] = { (uint8_t)(value >> 24), (uint8_t)(value >> 16),
                         (uint8_t)(value >> 8), (uint8_t)value };
    [data appendBytes:bytes length:sizeof(bytes)];
}

static void SGPatchU32(NSMutableData *data, NSUInteger offset, uint32_t value) {
    uint8_t bytes[4] = { (uint8_t)(value >> 24), (uint8_t)(value >> 16),
                         (uint8_t)(value >> 8), (uint8_t)value };
    [data replaceBytesInRange:NSMakeRange(offset, 4) withBytes:bytes];
}

static BOOL SGEAC3FrameSize(const uint8_t *bytes, NSUInteger available, uint32_t *size) {
    if (available < 4 || bytes[0] != 0x0b || bytes[1] != 0x77) return NO;
    uint32_t value = (((((uint32_t)bytes[2] & 0x07) << 8) | bytes[3]) + 1) * 2;
    if (value < 6 || value > available) return NO;
    *size = value;
    return YES;
}

static BOOL SGFail(NSError **error, NSInteger code, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"SGExternalAudio" code:code userInfo:
        @{NSLocalizedDescriptionKey: message}];
    return NO;
}

// Which plain codec entry the fragments must point at and how their frames describe themselves.
typedef enum {
    SGCodecEC3,    // frame headers carry their own byte sizes
    SGCodecFLAC,   // frames are found by sync + CRC-8, sized by the muxer or a CRC-16 footer
    SGCodecOther,  // everything else needs the muxer's declared sample sizes
} SGCodec;

static SGCodec SGCodecOf(const uint8_t *fourcc) {
    if (SGBoxIs(fourcc, "ec-3")) return SGCodecEC3;
    if (SGBoxIs(fourcc, "fLaC") || SGBoxIs(fourcc, "flac")) return SGCodecFLAC;
    return SGCodecOther;
}

static uint8_t SGCRC8(uint8_t crc, uint8_t byte) {
    crc ^= byte;
    for (int i = 0; i < 8; i++)
        crc = (crc & 0x80) ? (uint8_t)((crc << 1) ^ 0x07) : (uint8_t)(crc << 1);
    return crc;
}

static uint16_t SGCRC16(uint16_t crc, uint8_t byte) {
    crc ^= (uint16_t)byte << 8;
    for (int i = 0; i < 8; i++)
        crc = (crc & 0x8000) ? (uint16_t)((crc << 1) ^ 0x8005) : (uint16_t)(crc << 1);
    return crc;
}

// The CENC counter block for one AES block of a sample: the sample's IV in the high bits, the
// block index counting up from zero underneath (an 8-byte IV is the common case; a 16-byte one
// fills the whole counter and the index carries into it).
static void SGCounterBlock(uint8_t out[16], const uint8_t *iv, int ivSize, uint64_t index) {
    memset(out, 0, 16);
    memcpy(out, iv, (NSUInteger)(ivSize == 16 ? 16 : 8));
    uint8_t add[8];
    for (int i = 0; i < 8; i++) add[i] = (uint8_t)(index >> (56 - 8 * i));
    int at = 15;
    unsigned carry = 0;
    for (int i = 7; i >= 0 && at >= 0; i--) {
        unsigned value = out[at] + add[i] + carry;
        out[at] = (uint8_t)value;
        carry = value >> 8;
        at--;
    }
    while (carry && at >= 0) {
        unsigned value = out[at] + carry;
        out[at] = (uint8_t)value;
        carry = value >> 8;
        at--;
    }
}

// Reads one sample's bytes through its own counter stream (or plain when key is NULL). The
// keystream arrives in 256-byte chunks so a hi-res FLAC frame of tens of kilobytes never
// touches a fixed buffer.
typedef struct {
    const uint8_t *data;
    NSUInteger length;
    NSUInteger offset;
    const uint8_t *key;
    uint8_t iv[16];
    int ivSize;
    uint64_t block;
    uint8_t keystream[256];
    uint32_t used;
} SGSampleReader;

static void SGSampleReaderInit(SGSampleReader *reader, const uint8_t *data, NSUInteger length,
                               const uint8_t *key, const uint8_t *iv, int ivSize) {
    memset(reader, 0, sizeof(*reader));
    reader->data = data;
    reader->length = length;
    reader->key = key;
    reader->used = sizeof(reader->keystream);  // the buffer starts empty; the first read fills it
    if (key && iv && (ivSize == 8 || ivSize == 16)) {
        memcpy(reader->iv, iv, (NSUInteger)ivSize);
        reader->ivSize = ivSize;
    } else if (key) {
        reader->key = NULL;  // an unusable counter reads plain rather than garbage
    }
}

static uint8_t SGSampleRead(SGSampleReader *reader) {
    if (reader->offset >= reader->length) return 0;
    uint8_t byte = reader->data[reader->offset++];
    if (reader->key) {
        if (reader->used >= sizeof(reader->keystream)) {
            uint8_t counters[256];
            for (int j = 0; j < 16; j++)
                SGCounterBlock(counters + (NSUInteger)j * 16, reader->iv, reader->ivSize,
                    reader->block + (uint64_t)j);
            size_t moved = 0;
            CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, reader->key, kCCKeySizeAES128,
                NULL, counters, sizeof(counters), reader->keystream, sizeof(reader->keystream),
                &moved);
            reader->block += 16;
            reader->used = 0;
        }
        byte ^= reader->keystream[reader->used++];
    }
    return byte;
}

// A FLAC frame starts with a fixed sync and a self-checking header; the header's own CRC-8
// pins its length, since the optional block-size and sample-rate bytes vary per stream.
static BOOL SGFLACSync(uint8_t first, uint8_t second) {
    return first == 0xff && (second & 0xfe) == 0xf8;
}

// What the frame headers say about the stream, for the STREAMINFO block of the native FLAC
// file the clear copy ships as.
typedef struct {
    uint32_t blockSize;
    uint32_t sampleRate;
    uint32_t channels;
    uint32_t bits;
    uint64_t totalSamples;
    uint64_t frames;
} SGFLACStreamInfo;

// How many continuation bytes follow the first byte of the UTF-8-coded frame/sample
// number at header[4]. NSUIntegerMax marks an invalid lead byte. The optional block-size
// and sample-rate fields sit after the whole number, so their offsets depend on it.
static NSUInteger SGFLACNumberExtra(uint8_t number) {
    if (number < 0x80) return 0;
    if (number < 0xc0) return NSUIntegerMax;
    if (number < 0xe0) return 1;
    if (number < 0xf0) return 2;
    if (number < 0xf8) return 3;
    if (number < 0xfc) return 4;
    if (number < 0xfe) return 5;
    if (number == 0xfe) return 6;
    return NSUIntegerMax;
}

static uint32_t SGFLACBlockSize(uint32_t code, const uint8_t *header, NSUInteger available) {
    if (code == 1) return 192;
    if (code >= 2 && code <= 5) return 576u << (code - 2);
    if (code >= 8 && code <= 15) return 256u << (code - 8);
    NSUInteger extra = SGFLACNumberExtra(header[4]);
    if (extra == NSUIntegerMax) return 0;
    NSUInteger at = 5 + extra;
    if (code == 6) return at < available ? (uint32_t)header[at] + 1 : 0;
    if (code == 7)
        return at + 1 < available
            ? ((uint32_t)header[at] << 8 | header[at + 1]) + 1 : 0;
    return 0;
}

static uint32_t SGFLACSampleRate(uint32_t code, const uint8_t *header, NSUInteger available) {
    static const uint32_t rates[] = { 0, 88200, 176400, 192000, 8000, 16000, 22050, 24000,
        32000, 44100, 48000, 96000 };
    if (code < sizeof(rates) / sizeof(rates[0])) return rates[code];
    if (code < 12 || code > 14) return 0;
    NSUInteger extra = SGFLACNumberExtra(header[4]);
    if (extra == NSUIntegerMax) return 0;
    uint32_t blockCode = header[2] >> 4;
    NSUInteger at = 5 + extra + (blockCode == 6 ? 1 : blockCode == 7 ? 2 : 0);
    if (code == 12) return at < available ? (uint32_t)header[at] * 1000u : 0;
    if (at + 1 >= available) return 0;
    uint32_t value = (uint32_t)header[at] << 8 | header[at + 1];
    return code == 13 ? value : value * 10u;
}

static uint32_t SGFLACChannels(uint32_t code) {
    static const uint32_t counts[] = { 1, 2, 3, 4, 5, 6, 7, 8, 2, 2, 3, 4, 5, 6 };
    return code < sizeof(counts) / sizeof(counts[0]) ? counts[code] : 0;
}

static uint32_t SGFLACBits(uint32_t code) {
    static const uint32_t widths[] = { 0, 8, 12, 0, 16, 20, 24, 32 };
    return code < sizeof(widths) / sizeof(widths[0]) ? widths[code] : 0;
}

// Records a FLAC seek point for the frame just appended at `offset` with first sample
// `sample` — at most one per second, so a seek resolves to an exact frame instead of a scan.
// Points for frames larger than the 16-bit size field are skipped: a wrapped size would send
// the demuxer to a bogus offset.
static void SGFLACSeekPoint(NSMutableData *table, uint64_t sample, uint64_t offset,
                            uint32_t size, uint64_t *nextPointSample, uint32_t sampleRate) {
    if (sample < *nextPointSample) return;
    if (size == 0 || size > 0xffff) return;
    uint8_t record[18];
    for (int i = 0; i < 8; i++) record[i] = (uint8_t)(sample >> (56 - 8 * i));
    for (int i = 0; i < 8; i++) record[8 + i] = (uint8_t)(offset >> (56 - 8 * i));
    record[16] = (uint8_t)(size >> 8);
    record[17] = (uint8_t)size;
    [table appendBytes:record length:sizeof(record)];
    *nextPointSample = sample + (sampleRate ? sampleRate : 44100);
}

static NSUInteger SGFLACHeaderLength(const uint8_t *header) {
    NSUInteger extra = SGFLACNumberExtra(header[4]);
    if (extra == NSUIntegerMax) return 0;
    uint32_t code = header[2];
    uint32_t blockSize = code >> 4, rate = code & 0xf;
    NSUInteger blockExtra = blockSize == 6 ? 1 : blockSize == 7 ? 2 : 0;
    NSUInteger rateExtra = rate == 12 ? 1 : (rate == 13 || rate == 14) ? 2 : 0;
    return 5 + extra + blockExtra + rateExtra + 1;
}

static BOOL SGFLACHeaderValid(const uint8_t *header, NSUInteger available) {
    if (available < 6 || !SGFLACSync(header[0], header[1])) return NO;
    NSUInteger length = SGFLACHeaderLength(header);
    if (!length || length > available) return NO;
    uint8_t crc = 0;
    for (NSUInteger i = 0; i + 1 < length; i++) crc = SGCRC8(crc, header[i]);
    return crc == header[length - 1];
}

// The two bytes that would start the next sample, read through that sample's own counter
// stream; when the fragment has no room for them the boundary is simply accepted.
static BOOL SGFLACNextSampleSyncs(const uint8_t *payload, NSUInteger payloadLen, NSUInteger at,
                                  const uint8_t *key, const uint8_t *iv, int ivSize) {
    if (at + 2 > payloadLen) return YES;
    SGSampleReader probe;
    SGSampleReaderInit(&probe, payload + at, payloadLen - at, key, iv, ivSize);
    return SGFLACSync(SGSampleRead(&probe), SGSampleRead(&probe));
}

// Walks one FLAC sample of the fragment payload. The header carries no byte length, so the
// size comes from the muxer's declared sample sizes when present, from the CRC-16 footer of
// the frame (anchored by the next sample's sync) when not, and from what remains for the
// fragment's last sample.
static BOOL SGFLACSampleAt(const uint8_t *payload, NSUInteger payloadLen, NSUInteger pos,
                           const uint8_t *key, const uint8_t *iv, int ivSize, uint32_t declared,
                           const uint8_t *nextIv, BOOL isLast, uint32_t *sizeOut,
                           NSMutableData *sampleData, SGFLACStreamInfo *infoOut, NSError **error) {
    NSUInteger remaining = payloadLen - pos;
    if (remaining < 2) return SGFail(error, 6, @"an encrypted frame is truncated");
    uint8_t header[24];
    NSUInteger headerAvail = MIN(remaining, sizeof(header));
    SGSampleReader reader;
    SGSampleReaderInit(&reader, payload + pos, headerAvail, key, iv, ivSize);
    for (NSUInteger i = 0; i < headerAvail; i++) header[i] = SGSampleRead(&reader);
    if (!SGFLACHeaderValid(header, headerAvail))
        return SGFail(error, 6, @"a frame did not decrypt to FLAC");
    if (infoOut) {
        uint32_t block = SGFLACBlockSize(header[2] >> 4, header, headerAvail);
        infoOut->totalSamples += block;
        infoOut->frames += 1;
        if (!infoOut->sampleRate) {
            uint32_t rate = SGFLACSampleRate(header[2] & 0xf, header, headerAvail);
            uint32_t channels = SGFLACChannels(header[3] >> 4);
            uint32_t bits = SGFLACBits((header[3] >> 1) & 7);
            if (block && rate && channels && bits) {
                infoOut->blockSize = block;
                infoOut->sampleRate = rate;
                infoOut->channels = channels;
                infoOut->bits = bits;
            }
        }
    }
    NSUInteger headerLen = SGFLACHeaderLength(header);
    uint32_t size = 0;
    if (declared) {
        if (declared < headerLen + 2 || declared > remaining)
            return SGFail(error, 6, @"a frame's declared size does not fit");
        size = declared;
    } else if (isLast) {
        // the fragment's final frame: its CRC-16 footer says where it ends (padding the muxer
        // appended after the last frame stays out), and what remains is the fallback
        SGSampleReaderInit(&reader, payload + pos, remaining, key, iv, ivSize);
        uint16_t crcPast = 0, crcRecent = 0;
        uint8_t previous = 0;
        for (NSUInteger j = 0; j < remaining; j++) {
            uint8_t byte = SGSampleRead(&reader);
            uint16_t crcNow = SGCRC16(crcRecent, byte);
            if (j + 1 >= headerLen + 3
                && crcPast == (uint16_t)(((uint16_t)previous << 8) | byte)) {
                size = (uint32_t)(j + 1);
                break;
            }
            crcPast = crcRecent;
            crcRecent = crcNow;
            previous = byte;
        }
        if (!size) {
            if (remaining < headerLen + 2) return SGFail(error, 6, @"a frame is truncated");
            size = (uint32_t)remaining;
        }
    } else {
        SGSampleReaderInit(&reader, payload + pos, remaining, key, iv, ivSize);
        uint16_t crcPast = 0, crcRecent = 0;
        uint8_t previous = 0;
        for (NSUInteger j = 0; j < remaining; j++) {
            uint8_t byte = SGSampleRead(&reader);
            uint16_t crcNow = SGCRC16(crcRecent, byte);
            // a frame ending at j+1 is real when its CRC-16 footer matches and the next
            // sample's bytes decrypt to a FLAC sync
            if (j + 1 >= headerLen + 3
                && crcPast == (uint16_t)(((uint16_t)previous << 8) | byte)
                && SGFLACNextSampleSyncs(payload, payloadLen, pos + j + 1, key, nextIv, ivSize)) {
                size = (uint32_t)(j + 1);
                break;
            }
            crcPast = crcRecent;
            crcRecent = crcNow;
            previous = byte;
        }
        if (!size) return SGFail(error, 6, @"a FLAC frame boundary was not found");
    }
    void *frame = malloc(size);
    if (!frame) return SGFail(error, 6, @"a frame's memory did not come together");
    SGSampleReaderInit(&reader, payload + pos, size, key, iv, ivSize);
    for (uint32_t i = 0; i < size; i++) ((uint8_t *)frame)[i] = SGSampleRead(&reader);
    [sampleData appendBytes:frame length:size];
    free(frame);
    *sizeOut = size;
    return YES;
}

// A non-FLAC sample only sizes itself through the muxer's declared sample sizes; the
// fragment's last sample is whatever remains. Sealed samples stream through their own counter.
static BOOL SGPlainSampleAt(const uint8_t *payload, NSUInteger payloadLen, NSUInteger pos,
                            const uint8_t *key, const uint8_t *iv, int ivSize, uint32_t declared,
                            BOOL isLast, uint32_t *sizeOut, NSMutableData *sampleData,
                            NSError **error) {
    NSUInteger remaining = payloadLen - pos;
    uint32_t size = 0;
    if (declared) {
        if (declared > remaining) return SGFail(error, 6, @"a frame overruns its fragment");
        size = declared;
    } else if (isLast) {
        size = (uint32_t)remaining;
    } else {
        return SGFail(error, 6, @"a fragment needs sample sizes");
    }
    if (key) {
        SGSampleReader reader;
        SGSampleReaderInit(&reader, payload + pos, size, key, iv, ivSize);
        void *frame = malloc(size);
        if (!frame) return SGFail(error, 6, @"a frame's memory did not come together");
        for (uint32_t i = 0; i < size; i++) ((uint8_t *)frame)[i] = SGSampleRead(&reader);
        [sampleData appendBytes:frame length:size];
        free(frame);
    } else {
        [sampleData appendBytes:payload + pos length:size];
    }
    *sizeOut = size;
    return YES;
}

// AES blocks `startBlock` .. `startBlock + blocks - 1` of one sample's counter stream:
// counter blocks (hi = iv0, lo = block index). Only the blocks a frame actually needs are
// encrypted, so a 768-byte frame costs 48 AES blocks instead of 256.
static BOOL SGKeystream(const uint8_t *key, uint64_t highHalf, uint32_t startBlock,
                        uint32_t blocks, uint8_t *out, NSError **error) {
    if (blocks == 0) return YES;
    if (blocks > 256) {
        SGFail(error, 1, @"keystream request exceeds an EC-3 frame");
        return NO;
    }
    uint8_t counters[4096];
    for (uint32_t j = 0; j < blocks; j++) {
        uint64_t lowHalf = (uint64_t)startBlock + j;
        uint8_t *block = counters + (NSUInteger)j * 16;
        for (int i = 0; i < 8; i++) block[i] = (uint8_t)(highHalf >> (56 - 8 * i));
        for (int i = 0; i < 8; i++) block[8 + i] = (uint8_t)(lowHalf >> (56 - 8 * i));
    }
    size_t bytes = (size_t)blocks * 16;
    size_t moved = 0;
    CCCryptorStatus status = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode, key,
        kCCKeySizeAES128, NULL, counters, bytes, out, bytes, &moved);
    if (status != kCCSuccess || moved != bytes) {
        if (error) *error = [NSError errorWithDomain:@"SGExternalAudio" code:1 userInfo:
            @{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"keystream failed (%d)", status]}];
        return NO;
    }
    return YES;
}

NSData *SGExternalDecryptCENC(NSData *sealed, NSString *keyHex, double referenceDuration,
                              NSError **error) {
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

    const uint8_t *bytes = sealed.bytes;
    NSUInteger length = sealed.length;
    if (length >= 4 && memcmp(bytes, "fLaC", 4) == 0) return sealed;  // already a plain FLAC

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
    // The muxer ships the encrypted sample entry (enca) beside the plain codec entry; the
    // plain entry's fourcc says how frames describe themselves, its position is what the
    // decrypted fragments must point at, and its tenc gives the counter's IV size.
    NSUInteger entriesEnd = stsdOff + stsdSize;
    NSUInteger entry = stsdOff + 16;
    uint32_t declaredEntries = SGReadU32(bytes, stsdOff + 12);
    NSUInteger sealedEntryOff = 0, plainEntryOff = 0;
    uint32_t sealedEntrySize = 0, plainEntrySize = 0;
    NSUInteger sealedEntryIndex = 0, entryCount = 0;
    while (entry + 8 <= entriesEnd && (declaredEntries == 0 || entryCount < declaredEntries)) {
        uint32_t size = SGReadU32(bytes, entry);
        if (size < 8 || entry + size > entriesEnd) break;
        entryCount++;
        const uint8_t *type = bytes + entry + 4;
        if (SGBoxIs(type, "enca") || SGBoxIs(type, "encv") ||
            SGBoxIs(type, "encs") || SGBoxIs(type, "enct")) {
            if (!sealedEntryOff) { sealedEntryOff = entry; sealedEntrySize = size;
                sealedEntryIndex = entryCount; }
        } else if (plainEntryOff == 0) {
            plainEntryOff = entry;  // the first plain entry is the codec the fragments use
            plainEntrySize = size;
        }
        entry += size;
    }
    // Some ladders seal the only entry and just name the original codec in its frma; that
    // entry is then converted to the plain one the fragments must point at.
    BOOL convertSealed = NO;
    uint8_t plainFourcc[4] = {0};
    if (!plainEntryOff) {
        if (!sealedEntryOff && entriesEnd > stsdOff + 24) {
            // a lone entry whose own size field is also garbage spans the rest of stsd
            sealedEntryOff = stsdOff + 16;
            sealedEntrySize = (uint32_t)(entriesEnd - sealedEntryOff);
            sealedEntryIndex = 1;
        }
        uint32_t frmaSize; NSUInteger frmaOff;
        if (!sealedEntryOff ||
            !SGEntryFind(bytes, sealedEntryOff, sealedEntryOff + sealedEntrySize, "frma",
                &frmaSize, &frmaOff, 2) || frmaSize < 12) {
            SGFail(error, 3, @"stsd has no plain codec entry");
            return nil;
        }
        memcpy(plainFourcc, bytes + frmaOff + 8, 4);
        convertSealed = YES;
        plainEntryOff = sealedEntryOff;
        plainEntrySize = sealedEntrySize;
    }
    SGCodec codec = SGCodecOf(convertSealed ? plainFourcc : bytes + plainEntryOff + 4);
    // the plain entry's 1-based position among all stsd entries is what fragments point at
    uint32_t plainEntryIndex = convertSealed ? (uint32_t)sealedEntryIndex : 1;
    if (!convertSealed) {
        for (NSUInteger scan = stsdOff + 16; scan + 8 <= plainEntryOff;) {
            uint32_t size = SGReadU32(bytes, scan);
            if (size < 8 || scan + size > plainEntryOff) break;
            plainEntryIndex++;
            scan += size;
        }
    }
    int ivSize = 8;
    if (sealedEntryOff) {
        uint32_t tencSize; NSUInteger tencOff;
        if (SGEntryFind(bytes, sealedEntryOff, sealedEntryOff + sealedEntrySize, "tenc",
            &tencSize, &tencOff, 3) && tencSize >= 8 + 22) {
            const uint8_t *tenc = bytes + tencOff + 8;
            NSInteger parsed = tenc[0] == 0 ? tenc[21] : tenc[5];
            if (parsed == 8 || parsed == 16) ivSize = (int)parsed;
        }
    }
    // FLAC frames often leave the rate code at zero (STREAMINFO holds it), so the muxer's own
    // dfLa — or the audio entry's fields — are the authoritative stream description
    uint32_t containerRate = 0, containerBlock = 0, containerChannels = 0, containerBits = 0;
    uint64_t containerTotal = 0;
    if (codec == SGCodecFLAC) {
        uint32_t dfLaSize = 0; NSUInteger dfLaOff = 0;
        if ((sealedEntryOff && SGEntryFind(bytes, sealedEntryOff, sealedEntryOff + sealedEntrySize,
                "dfLa", &dfLaSize, &dfLaOff, 2))
            || SGEntryFind(bytes, plainEntryOff, plainEntryOff + plainEntrySize,
                "dfLa", &dfLaSize, &dfLaOff, 2)) {
            const uint8_t *d = bytes + dfLaOff;
            if (dfLaSize >= 8 + 8 + 34) {
                // body: version/flags, then the STREAMINFO metadata block
                const uint8_t *si = d + 16;
                containerBlock = ((uint32_t)si[0] << 8) | si[1];
                uint64_t packed = 0;
                for (int i = 0; i < 8; i++) packed = (packed << 8) | si[10 + i];
                containerRate = (uint32_t)(packed >> 44);
                containerChannels = (uint32_t)((packed >> 41) & 7) + 1;
                containerBits = (uint32_t)((packed >> 36) & 0x1f) + 1;
                containerTotal = packed & 0xfffffffffULL;
            }
        }
    }
    // The encrypted entry stays in place; the fragments are repointed at the plain entry, and
    // AVFoundation parses the track from the fragments as they are.
    // The default frame duration lives in trex (mvex); the fallback is the codec's usual
    // frame (an EC-3 frame is 1536 samples, a FLAC frame its block size).
    uint32_t trexSize; NSUInteger trexOff;
    uint32_t frameDuration = codec == SGCodecEC3 ? 1536 : codec == SGCodecFLAC ? 4096 : 1024;
    BOOL hasTrex = SGDeepFind(bytes, moovOff + 8, moovOff + moovSize, "trex", &trexSize, &trexOff);
    uint32_t trexDuration = 0;
    if (hasTrex && trexSize >= 8 + 24) {
        // trex: version/flags(4) track_id(4) default_sample_description_index(4)
        //       default_sample_duration(4) ...
        trexDuration = (uint32_t)((bytes[trexOff+8+12] << 24) | (bytes[trexOff+8+13] << 16) |
            (bytes[trexOff+8+14] << 8) | bytes[trexOff+8+15]);
        if (trexDuration) frameDuration = trexDuration;
    }

    NSMutableData *out = [NSMutableData dataWithCapacity:length];
    SGWalk walk = { bytes, length, 0 };
    uint64_t decodeTime = 0;
    BOOL anyEncrypted = NO;
    BOOL anyRepaired = NO;
    NSUInteger moovOutOffset = 0;
    BOOL moovSeen = NO;
    SGFLACStreamInfo streamInfo = {0};   // what the frames themselves declare
    // The frames lead: their sample count is the content's length, and their headers are
    // where a stream's rate is actually encoded. The muxer's dfLa fills only what the
    // frames leave to STREAMINFO — the same container whose trun sizes and tfdt are
    // already known garbage — and never seeds the running sample count the seek table
    // is built from: seek points that start at the container's total play from the
    // wrong place while the clock reports the requested position, and nothing in the
    // mirror can see it.
    uint32_t firstTrackId = 0;           // the first fragment's track, for a trex injection
    NSMutableData *flacStream = codec == SGCodecFLAC
        ? [NSMutableData dataWithCapacity:length] : nil;  // the frames, in order
    NSMutableData *flacSeekTable = codec == SGCodecFLAC ? [NSMutableData data] : nil;
    uint64_t flacSeekNextSample = 0;

    uint32_t boxSize; const uint8_t *boxType; NSUInteger boxOff;
    while (SGBoxNext(&walk, &boxSize, &boxType, &boxOff)) {
        if (SGBoxIs(boxType, "sidx")) continue;  // indexes the old offsets; AVFoundation rewalks
        if (!SGBoxIs(boxType, "moof")) {
            if (SGBoxIs(boxType, "moov")) { moovOutOffset = out.length; moovSeen = YES; }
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
        SGFindSibling(traf, "tfdt", &tfdtSize, &tfdtOff);
        if (!hasTfhd || !hasTrun) {
            SGFail(error, 4, @"a traf without tfhd/trun");
            return nil;
        }
        if (!firstTrackId) firstTrackId = SGReadU32(bytes, tfhdOff + 12);
        if (tfhdSize < 16 || trunSize < 16 || (mdatSize < 8)) {
            SGFail(error, 4, @"a fragment header is truncated");
            return nil;
        }
        uint32_t tfhdFlags = SGReadU32(bytes, tfhdOff + 8) & 0x00ffffff;
        if (tfhdFlags & ~0x03003b) {
            SGFail(error, 4, @"the tfhd uses unsupported fields");
            return nil;
        }
        uint32_t trunFull = SGReadU32(bytes, trunOff + 8);
        uint32_t trFlags = trunFull & 0x00ffffff;
        uint32_t trCount = SGReadU32(bytes, trunOff + 12);
        if ((trFlags & ~0x00000f05) || trCount > mdatSize / 6) {
            SGFail(error, 4, @"the trun uses unsupported sample fields");
            return nil;
        }

        NSUInteger trunEnd = trunOff + trunSize;
        NSUInteger cursor = trunOff + 16;
        int32_t dataOffset = 0;
        if (trFlags & 1) {
            if (cursor + 4 > trunEnd) {
                SGFail(error, 4, @"the trun data offset is truncated");
                return nil;
            }
            dataOffset = (int32_t)SGReadU32(bytes, cursor);
            cursor += 4;
        }
        uint32_t firstSampleFlags = 0;
        if (trFlags & 4) {
            if (cursor + 4 > trunEnd) {
                SGFail(error, 4, @"the trun first-sample flags are truncated");
                return nil;
            }
            firstSampleFlags = SGReadU32(bytes, cursor);
            cursor += 4;
        }

        NSMutableArray<NSData *> *durations = [NSMutableArray arrayWithCapacity:trCount];
        NSMutableArray<NSData *> *sampleFlags = [NSMutableArray arrayWithCapacity:trCount];
        NSMutableArray<NSData *> *compositionOffsets = [NSMutableArray arrayWithCapacity:trCount];
        NSMutableArray<NSNumber *> *declaredSizes = [NSMutableArray arrayWithCapacity:trCount];
        BOOL malformedTrun = NO;
        for (uint32_t n = 0; n < trCount; n++) {
            if (trFlags & 0x100) {
                if (cursor + 4 > trunEnd) { malformedTrun = YES; break; }
                [durations addObject:[NSData dataWithBytes:bytes + cursor length:4]];
                cursor += 4;
            }
            if (trFlags & 0x200) {
                if (cursor + 4 > trunEnd) { malformedTrun = YES; break; }
                [declaredSizes addObject:@(SGReadU32(bytes, cursor))];
                cursor += 4;
            }
            if (trFlags & 0x400) {
                if (cursor + 4 > trunEnd) { malformedTrun = YES; break; }
                [sampleFlags addObject:[NSData dataWithBytes:bytes + cursor length:4]];
                cursor += 4;
            }
            if (trFlags & 0x800) {
                if (cursor + 4 > trunEnd) { malformedTrun = YES; break; }
                [compositionOffsets addObject:[NSData dataWithBytes:bytes + cursor length:4]];
                cursor += 4;
            }
        }
        if (malformedTrun || cursor != trunEnd) {
            SGFail(error, 4, @"the trun sample fields are truncated");
            return nil;
        }

        NSUInteger mdatPayload = mdatOff + 8;
        NSUInteger mdatEnd = mdatOff + mdatSize;
        NSUInteger dataStart = mdatPayload;
        if (trFlags & 1) {
            NSUInteger tfhdCursor = tfhdOff + 16;
            uint64_t base = boxOff;
            if (tfhdFlags & 1) {
                if (tfhdCursor + 8 > tfhdOff + tfhdSize) {
                    SGFail(error, 4, @"the tfhd base data offset is truncated");
                    return nil;
                }
                base = SGReadU64(bytes, tfhdCursor);
            }
            int64_t start = (int64_t)base + dataOffset;
            if (start == (int64_t)mdatOff) start += 8;
            if (start < (int64_t)mdatPayload || start > (int64_t)mdatEnd) {
                SGFail(error, 4, @"the trun data offset is outside mdat");
                return nil;
            }
            dataStart = (NSUInteger)start;
        }
        NSUInteger dataLen = mdatEnd - dataStart;
        NSMutableArray<NSNumber *> *sizes = [NSMutableArray arrayWithCapacity:trCount];
        uint64_t fragmentDuration = 0;
        NSMutableData *sampleData = [NSMutableData dataWithCapacity:MIN(dataLen, (NSUInteger)65536)];
        if (hasSenc) {
            anyEncrypted = YES;
            if (sencSize < 16 || sencOff + sencSize > trafOff + trafSize) {
                SGFail(error, 5, @"senc is truncated");
                return nil;
            }
            uint32_t sencFlags = SGReadU32(bytes, sencOff + 8) & 0x00ffffff;
            uint32_t sencCount = SGReadU32(bytes, sencOff + 12);
            if (sencCount != trCount || sencFlags != 0 ||
                (uint64_t)16 + (uint64_t)trCount * (uint64_t)ivSize > sencSize) {
                SGFail(error, 5, @"senc does not describe plain full-sample encryption");
                return nil;
            }
            NSUInteger pos = 0;
            for (uint32_t n = 0; n < trCount && codec == SGCodecEC3; n++) {
                uint64_t iv = SGReadU64(bytes, sencOff + 16 + (NSUInteger)n * 8);
                if (pos > dataLen || dataLen - pos < 16) {
                    SGFail(error, 6, @"an encrypted frame is truncated");
                    return nil;
                }
                const uint8_t *frame = bytes + dataStart + pos;
                uint8_t ksBytes[4096];
                if (!SGKeystream(key, iv, 0, 1, ksBytes, error)) return nil;
                uint8_t head[16];
                for (int j = 0; j < 16; j++) head[j] = frame[j] ^ ksBytes[j];
                if (head[0] != 0x0b || head[1] != 0x77) {
                    SGFail(error, 6, [NSString stringWithFormat:
                        @"frame %u did not decrypt to EC-3", n]);
                    return nil;
                }
                uint32_t size = (uint32_t)(((((head[2] & 0x07) << 8) | head[3]) + 1) * 2);
                if (size < 6 || size > dataLen - pos ||
                    ((trFlags & 0x200) && size != declaredSizes[n].unsignedIntValue)) {
                    SGFail(error, 6, @"a frame overruns its fragment");
                    return nil;
                }
                uint32_t blocks = (size + 15) / 16;
                if (blocks > 1
                    && !SGKeystream(key, iv, 1, blocks - 1, ksBytes + 16, error))
                    return nil;
                uint8_t plainBytes[4096];
                for (uint32_t j = 0; j < size; j++) plainBytes[j] = frame[j] ^ ksBytes[j];
                [sampleData appendBytes:plainBytes length:size];
                [sizes addObject:@(size)];
                pos += size;
                fragmentDuration += (trFlags & 0x100)
                    ? SGReadU32(durations[n].bytes, 0) : frameDuration;
            }
            // FLAC (and any other plain-codec sample) walks through the sample's own counter
            // stream without a fixed frame cap: hi-res FLAC frames dwarf an EC-3 frame.
            for (uint32_t n = 0; n < trCount && codec != SGCodecEC3; n++) {
                const uint8_t *iv = bytes + sencOff + 16 + (NSUInteger)n * ivSize;
                const uint8_t *nextIv = n + 1 < trCount
                    ? bytes + sencOff + 16 + (NSUInteger)(n + 1) * ivSize : NULL;
                uint32_t declared = (trFlags & 0x200) ? declaredSizes[n].unsignedIntValue : 0;
                uint32_t size = 0;
                BOOL last = n + 1 == trCount;
                uint64_t pointSample = streamInfo.totalSamples;
                NSUInteger pointOffset = flacStream.length;
                if (codec == SGCodecFLAC
                    ? !SGFLACSampleAt(bytes + dataStart, dataLen, pos, key, iv, ivSize, declared,
                        nextIv, last, &size, flacStream, &streamInfo, error)
                    : !SGPlainSampleAt(bytes + dataStart, dataLen, pos, key, iv, ivSize, declared,
                        last, &size, sampleData, error))
                    return nil;
                if (flacStream)
                    SGFLACSeekPoint(flacSeekTable, pointSample, pointOffset, size,
                        &flacSeekNextSample, streamInfo.sampleRate);
                [sizes addObject:@(size)];
                pos += size;
                fragmentDuration += (trFlags & 0x100)
                    ? SGReadU32(durations[n].bytes, 0) : frameDuration;
            }
        } else if (codec == SGCodecEC3) {
            NSUInteger pos = 0;
            BOOL covered = YES;
            for (uint32_t n = 0; n < trCount; n++) {
                if (pos > dataLen) { covered = NO; break; }
                uint32_t size = 0;
                if ((trFlags & 0x200) && declaredSizes[n].unsignedIntValue) {
                    size = declaredSizes[n].unsignedIntValue;
                    uint32_t actualSize = 0;
                    if (size > dataLen - pos ||
                        !SGEAC3FrameSize(bytes + dataStart + pos, dataLen - pos, &actualSize)
                        || actualSize != size) { covered = NO; break; }
                } else if (!SGEAC3FrameSize(bytes + dataStart + pos, dataLen - pos, &size)) {
                    covered = NO;
                    break;
                }
                [sizes addObject:@(size)];
                [sampleData appendBytes:bytes + dataStart + pos length:size];
                pos += size;
                fragmentDuration += (trFlags & 0x100)
                    ? SGReadU32(durations[n].bytes, 0) : frameDuration;
            }
            if (!covered) {
                SGFail(error, 6, @"a plain fragment's frames do not cover it");
                return nil;
            }
        } else {
            NSUInteger pos = 0;
            for (uint32_t n = 0; n < trCount; n++) {
                uint32_t declared = (trFlags & 0x200) ? declaredSizes[n].unsignedIntValue : 0;
                uint32_t size = 0;
                BOOL last = n + 1 == trCount;
                uint64_t pointSample = streamInfo.totalSamples;
                NSUInteger pointOffset = flacStream.length;
                if (codec == SGCodecFLAC
                    ? !SGFLACSampleAt(bytes + dataStart, dataLen, pos, NULL, NULL, 0, declared,
                        NULL, last, &size, flacStream, &streamInfo, error)
                    : !SGPlainSampleAt(bytes + dataStart, dataLen, pos, NULL, NULL, 0, declared,
                        last, &size, sampleData, error))
                    return nil;
                if (flacStream)
                    SGFLACSeekPoint(flacSeekTable, pointSample, pointOffset, size,
                        &flacSeekNextSample, streamInfo.sampleRate);
                [sizes addObject:@(size)];
                pos += size;
                fragmentDuration += (trFlags & 0x100)
                    ? SGReadU32(durations[n].bytes, 0) : frameDuration;
            }
        }
        if (codec == SGCodecFLAC) {
            // the clear copy ships as a native FLAC stream, so no fragment is rebuilt for it
            anyRepaired = YES;
            decodeTime += fragmentDuration;
            continue;
        }
        dataLen = sampleData.length;

        // Rebuild sample sizes and offsets, dropping auxiliary encryption boxes and unreferenced padding.
        uint32_t removed = 0;
        SGWalk children = { bytes, trafOff + trafSize, trafOff + 8 };
        uint32_t cs; const uint8_t *ct; NSUInteger co;
        while (SGBoxNext(&children, &cs, &ct, &co)) {
            if (SGBoxIs(ct, "senc") || SGBoxIs(ct, "saiz") || SGBoxIs(ct, "saio"))
                removed += cs;
        }
        NSUInteger trunNewSize = 20 + ((trFlags & 4) ? 4 : 0) +
            (NSUInteger)trCount * (4 + ((trFlags & 0x100) ? 4 : 0) +
                ((trFlags & 0x400) ? 4 : 0) + ((trFlags & 0x800) ? 4 : 0));
        NSUInteger tfhdNewSize = tfhdSize - ((tfhdFlags & 1) ? 8 : 0) +
            ((tfhdFlags & 2) ? 0 : 4);
        NSUInteger trafChildrenSize = trafSize - 8;
        if (trunNewSize > UINT32_MAX || tfhdNewSize > UINT32_MAX ||
            tfhdSize > trafChildrenSize || removed > trafChildrenSize - tfhdSize ||
            trunSize > trafChildrenSize - tfhdSize - removed) {
            SGFail(error, 4, @"the fragment boxes exceed their container");
            return nil;
        }
        NSUInteger trafNewPayload = (trafSize - 8) - removed - tfhdSize - trunSize +
            tfhdNewSize + trunNewSize;
        uint32_t moofHeaderSize = (uint32_t)(trafOff - boxOff);  // moof box + mfhd
        if ((uint64_t)moofHeaderSize + 8 + trafNewPayload > UINT32_MAX - 8) {
            SGFail(error, 4, @"the rebuilt fragment is too large");
            return nil;
        }
        uint32_t newMoofSize = (uint32_t)(moofHeaderSize + 8 + trafNewPayload);
        uint32_t rebuiltTrunFlags = (trFlags & ~0x002u) | 0x001u | 0x200u;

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
                uint8_t header[8] = { (uint8_t)((uint32_t)trunNewSize >> 24),
                                      (uint8_t)((uint32_t)trunNewSize >> 16),
                                      (uint8_t)((uint32_t)trunNewSize >> 8),
                                      (uint8_t)trunNewSize,
                                      't', 'r', 'u', 'n' };
                [trun appendBytes:header length:8];
                uint8_t flags[4] = { bytes[trunOff+8], (uint8_t)(rebuiltTrunFlags >> 16),
                                     (uint8_t)(rebuiltTrunFlags >> 8), (uint8_t)rebuiltTrunFlags };
                [trun appendBytes:flags length:4];
                [trun appendBytes:bytes + trunOff + 12 length:4];  // sample count
                SGAppendU32(trun, newMoofSize + 8);
                if (trFlags & 4) SGAppendU32(trun, firstSampleFlags);
                for (uint32_t n = 0; n < trCount; n++) {
                    if (trFlags & 0x100) [trun appendData:durations[n]];
                    SGAppendU32(trun, sizes[n].unsignedIntValue);
                    if (trFlags & 0x400) [trun appendData:sampleFlags[n]];
                    if (trFlags & 0x800) [trun appendData:compositionOffsets[n]];
                }
                [newMoof appendData:trun];
                continue;
            }
            if (SGBoxIs(rbType, "tfhd")) {
                NSUInteger tfhdEnd = tfhdOff + tfhdSize;
                NSMutableData *tfhd = [NSMutableData dataWithCapacity:tfhdNewSize];
                uint8_t header[8] = { (uint8_t)(tfhdNewSize >> 24), (uint8_t)(tfhdNewSize >> 16),
                                      (uint8_t)(tfhdNewSize >> 8), (uint8_t)tfhdNewSize,
                                      't', 'f', 'h', 'd' };
                [tfhd appendBytes:header length:8];
                uint32_t rebuiltFlags = (tfhdFlags & ~1u) | 0x020002;
                uint8_t fullbox[4] = { bytes[tfhdOff+8], (uint8_t)(rebuiltFlags >> 16),
                                       (uint8_t)(rebuiltFlags >> 8), (uint8_t)rebuiltFlags };
                [tfhd appendBytes:fullbox length:4];
                [tfhd appendBytes:bytes + tfhdOff + 12 length:4];  // track id
                NSUInteger field = tfhdOff + 16;
                if (tfhdFlags & 1) field += 8;
                if (field > tfhdEnd) {
                    SGFail(error, 4, @"the tfhd fields are truncated");
                    return nil;
                }
                SGAppendU32(tfhd, plainEntryIndex);  // the plain codec entry the fragments use
                if (tfhdFlags & 2) field += 4;
                if (tfhdFlags & 8) {
                    if (field + 4 > tfhdEnd) { SGFail(error, 4, @"the tfhd duration is truncated"); return nil; }
                    [tfhd appendBytes:bytes + field length:4]; field += 4;
                }
                if (tfhdFlags & 0x10) {
                    if (field + 4 > tfhdEnd) { SGFail(error, 4, @"the tfhd sample size is truncated"); return nil; }
                    [tfhd appendBytes:bytes + field length:4]; field += 4;
                }
                if (tfhdFlags & 0x20) {
                    if (field + 4 > tfhdEnd) { SGFail(error, 4, @"the tfhd sample flags are truncated"); return nil; }
                    [tfhd appendBytes:bytes + field length:4];
                }
                [newMoof appendData:tfhd];
                continue;
            }
            if (SGBoxIs(rbType, "tfdt")) {
                if (rbSize < (bytes[rbOff+8] == 1 ? 20 : 16)) {
                    SGFail(error, 4, @"tfdt is truncated");
                    return nil;
                }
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
        anyRepaired = YES;
        if (dataLen > UINT32_MAX - 8) {
            SGFail(error, 4, @"the media fragment is too large");
            return nil;
        }
        uint8_t mdatHeader[8] = { (uint8_t)(((dataLen + 8) >> 24) & 0xff),
                                  (uint8_t)(((dataLen + 8) >> 16) & 0xff),
                                  (uint8_t)(((dataLen + 8) >> 8) & 0xff),
                                  (uint8_t)((dataLen + 8) & 0xff), 'm', 'd', 'a', 't' };
        [out appendBytes:mdatHeader length:8];
        [out appendData:sampleData];
        decodeTime += fragmentDuration;
    }
    // FLAC hands the frames over as a native FLAC stream: STREAMINFO from the frame headers
    // (the muxer's container quirks — tfdt, trex, trun sizes — never reach AVFoundation)
    BOOL frameRate = streamInfo.sampleRate != 0;
    if (!streamInfo.sampleRate && containerRate) streamInfo.sampleRate = containerRate;
    if (!streamInfo.channels && containerChannels) streamInfo.channels = containerChannels;
    if (!streamInfo.bits && containerBits) streamInfo.bits = containerBits;
    if (!streamInfo.blockSize && containerBlock) streamInfo.blockSize = containerBlock;
    if (!streamInfo.totalSamples && containerTotal) streamInfo.totalSamples = containerTotal;
    if (flacStream && flacStream.length && streamInfo.sampleRate) {
        NSUInteger points = flacSeekTable.length / 18;
        NSMutableData *flac = [NSMutableData dataWithCapacity:48 + flacSeekTable.length + flacStream.length];
        [flac appendBytes:"fLaC" length:4];
        uint8_t streamInfoBlock[34];
        memset(streamInfoBlock, 0, sizeof(streamInfoBlock));
        uint32_t block = streamInfo.blockSize;
        streamInfoBlock[0] = (uint8_t)(block >> 8);
        streamInfoBlock[1] = (uint8_t)block;
        streamInfoBlock[2] = streamInfoBlock[0];
        streamInfoBlock[3] = streamInfoBlock[1];
        // The labeled rate decides the playback speed. The frames' own count is the
        // content's length; the container's claimed total never is — the same muxer
        // writes garbage trun sizes. When the frames left the rate to STREAMINFO, the
        // count over the track's known length is the one remaining source of truth for
        // it; an explicit frame rate is never rewritten, and a relabel only happens to a
        // standard rate that genuinely explains the length (the muxer mislabel case).
        uint32_t rate = streamInfo.sampleRate;
        uint64_t total = streamInfo.totalSamples ? streamInfo.totalSamples : containerTotal;
        double fileDuration = total / (double)streamInfo.sampleRate;
        if (!frameRate && referenceDuration > 1 && fileDuration > 1) {
            double mismatch = fabs(fileDuration - referenceDuration) / referenceDuration;
            if (mismatch > 0.005 && mismatch < 0.1) {
                static const uint32_t standard[] = { 44100, 48000, 88200, 96000, 176400, 192000 };
                uint32_t calibrated = 0;
                for (unsigned i = 0; i < sizeof(standard) / sizeof(standard[0]); i++) {
                    double at = total / (double)standard[i];
                    if (standard[i] != streamInfo.sampleRate
                        && fabs(at - referenceDuration) / referenceDuration < 0.005) {
                        calibrated = standard[i];
                        break;
                    }
                }
                if (calibrated) {
                    NSLog(@"external: calibrating FLAC rate %u -> %u (file %.1f s, track %.1f s)",
                        rate, calibrated, fileDuration, referenceDuration);
                    rate = calibrated;
                }
            }
        }
        uint64_t packed = ((uint64_t)rate << 44) |
            ((uint64_t)(streamInfo.channels - 1) << 41) |
            ((uint64_t)(streamInfo.bits - 1) << 36) |
            (total & 0xfffffffffULL);
        for (int i = 0; i < 8; i++)
            streamInfoBlock[10 + i] = (uint8_t)(packed >> (56 - 8 * i));
        NSLog(@"external: flac unwrap: rate %u block %u ch %u bits %u total %llu (container %llu) frames %llu bytes %lu points %lu",
            rate, block, streamInfo.channels, streamInfo.bits,
            (unsigned long long)total, (unsigned long long)containerTotal,
            (unsigned long long)streamInfo.frames,
            (unsigned long)flacStream.length, (unsigned long)points);
        if (points) {
            // the seek table follows, so STREAMINFO is not the last metadata block
            [flac appendBytes:(uint8_t[]){ 0x00, 0, 0, 34 } length:4];
            [flac appendBytes:streamInfoBlock length:sizeof(streamInfoBlock)];
            uint32_t tableLength = (uint32_t)(points * 18);
            [flac appendBytes:(uint8_t[]){ 0x83, (uint8_t)(tableLength >> 16),
                (uint8_t)(tableLength >> 8), (uint8_t)tableLength } length:4];
            [flac appendData:flacSeekTable];
        } else {
            [flac appendBytes:(uint8_t[]){ 0x80, 0, 0, 34 } length:4];
            [flac appendBytes:streamInfoBlock length:sizeof(streamInfoBlock)];
        }
        [flac appendData:flacStream];
        if (error) *error = nil;
        return flac;
    }
    // Two moov repairs AVFoundation needs before it opens the file: a sample duration default
    // (a zero trex value or a missing mvex leaves every sample at length zero, which fails the
    // item) and the dfLaC box a fLaC sample entry must carry for the decoder to come up.
    if (moovSeen && (anyEncrypted || anyRepaired)) {
        // the trex patch uses input-relative offsets, so it runs before anything is inserted
        if (hasTrex && !trexDuration)
            SGPatchU32(out, moovOutOffset + (trexOff + 20 - moovOff), frameDuration);
        NSInteger moovDelta = 0;
        if (convertSealed) {
            // the sealed entry becomes the plain one: the original fourcc, the protection
            // boxes cut out, its audio fields refreshed, a missing dfLa synthesized
            uint32_t sinfSize = 0; NSUInteger sinfOff = 0;
            BOOL hasSinf = SGEntryFind(bytes, sealedEntryOff, sealedEntryOff + sealedEntrySize,
                "sinf", &sinfSize, &sinfOff, 2);
            NSUInteger head = hasSinf ? (sinfOff - sealedEntryOff) : sealedEntrySize;
            NSUInteger tail = hasSinf ? sealedEntrySize - (sinfOff + sinfSize - sealedEntryOff) : 0;
            NSMutableData *plain = [NSMutableData dataWithCapacity:sealedEntrySize + 64];
            [plain appendBytes:bytes + sealedEntryOff length:head];
            [plain appendBytes:bytes + sealedEntryOff + head + sinfSize length:tail];
            [plain replaceBytesInRange:NSMakeRange(4, 4) withBytes:plainFourcc length:4];
            if (streamInfo.channels) {
                uint8_t channels[2] = { (uint8_t)(streamInfo.channels >> 8),
                    (uint8_t)streamInfo.channels };
                [plain replaceBytesInRange:NSMakeRange(24, 2) withBytes:channels length:2];
            }
            if (streamInfo.bits) {
                uint8_t bits[2] = { 0, (uint8_t)streamInfo.bits };
                [plain replaceBytesInRange:NSMakeRange(26, 2) withBytes:bits length:2];
            }
            if (streamInfo.sampleRate) {
                uint8_t rate[4] = { (uint8_t)(streamInfo.sampleRate >> 8),
                    (uint8_t)streamInfo.sampleRate, 0, 0 };  // 16.16
                [plain replaceBytesInRange:NSMakeRange(32, 4) withBytes:rate length:4];
            }
            NSUInteger entryOut = moovOutOffset + (plainEntryOff - moovOff);
            [out replaceBytesInRange:NSMakeRange(entryOut, plainEntrySize)
                withBytes:plain.bytes length:plain.length];
            moovDelta = (NSInteger)plain.length - (NSInteger)plainEntrySize;
            SGPatchU32(out, entryOut, (uint32_t)plain.length);
            SGPatchU32(out, moovOutOffset + (stsdOff - moovOff),
                (uint32_t)((NSInteger)stsdSize + moovDelta));
        }
        if (!hasTrex && firstTrackId) {
            NSMutableData *mvex = [NSMutableData dataWithCapacity:8 + 24];
            SGAppendU32(mvex, 32);              // mvex size
            [mvex appendBytes:"mvex" length:4];
            SGAppendU32(mvex, 24);              // trex size
            [mvex appendBytes:"trex" length:4];
            SGAppendU32(mvex, 0);               // version/flags
            SGAppendU32(mvex, firstTrackId);
            SGAppendU32(mvex, plainEntryIndex);
            SGAppendU32(mvex, frameDuration);
            [out replaceBytesInRange:NSMakeRange(
                moovOutOffset + (NSUInteger)((NSInteger)moovSize + moovDelta), 0)
                withBytes:mvex.bytes length:mvex.length];
            moovDelta += mvex.length;
        }
        if (moovDelta)
            SGPatchU32(out, moovOutOffset, (uint32_t)((NSInteger)moovSize + moovDelta));
    }
    if (!anyEncrypted && !anyRepaired) {
        // nothing was sealed or repaired; the caller plays the original bytes
        return sealed;
    }
    if (error) *error = nil;
    return out;
}
