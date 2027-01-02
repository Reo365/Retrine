#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonCrypto.h>

#import "Shared/ExternalAudio/SGExternalDecrypt.h"

#define REQUIRE(test) do { if (!(test)) { \
    fprintf(stderr, "FAIL: %s\n", #test); return 1; \
} } while (0)

static void append32(NSMutableData *data, uint32_t value) {
    uint8_t bytes[] = { (uint8_t)(value >> 24), (uint8_t)(value >> 16),
                        (uint8_t)(value >> 8), (uint8_t)value };
    [data appendBytes:bytes length:sizeof(bytes)];
}

static void append64(NSMutableData *data, uint64_t value) {
    append32(data, (uint32_t)(value >> 32));
    append32(data, (uint32_t)value);
}

static NSData *box(const char *type, NSData *body) {
    NSMutableData *data = [NSMutableData data];
    append32(data, (uint32_t)body.length + 8);
    [data appendBytes:type length:4];
    [data appendData:body];
    return data;
}

static NSData *frame(uint8_t marker) {
    NSMutableData *data = [NSMutableData dataWithLength:32];
    uint8_t *bytes = data.mutableBytes;
    bytes[0] = 0x0b;
    bytes[1] = 0x77;
    bytes[2] = 0;
    bytes[3] = 15;
    for (NSUInteger i = 4; i < data.length; i++) bytes[i] = marker + (uint8_t)i;
    return data;
}

static NSData *sampleEntry(const char *type) {
    return box(type, [NSData data]);
}

static NSData *movie(uint32_t defaultDuration) {
    NSMutableData *stsdBody = [NSMutableData dataWithLength:8];
    uint8_t *header = stsdBody.mutableBytes;
    header[7] = 2;
    [stsdBody appendData:sampleEntry("enca")];
    [stsdBody appendData:sampleEntry("ec-3")];
    NSData *stsd = box("stsd", stsdBody);

    NSMutableData *trexBody = [NSMutableData dataWithLength:24];
    uint8_t *trex = trexBody.mutableBytes;
    trex[7] = 1;
    trex[11] = 1;
    trex[12] = (uint8_t)(defaultDuration >> 24);
    trex[13] = (uint8_t)(defaultDuration >> 16);
    trex[14] = (uint8_t)(defaultDuration >> 8);
    trex[15] = (uint8_t)defaultDuration;
    NSData *mvex = box("mvex", box("trex", trexBody));
    NSMutableData *moovBody = [NSMutableData dataWithData:stsd];
    [moovBody appendData:mvex];
    return box("moov", moovBody);
}

static NSData *encryptFrame(NSData *plain, uint64_t iv) {
    NSMutableData *counters = [NSMutableData data];
    uint32_t blocks = (uint32_t)((plain.length + 15) / 16);
    for (uint32_t block = 0; block < blocks; block++) {
        append64(counters, iv);
        append64(counters, block);
    }
    NSMutableData *stream = [NSMutableData dataWithLength:counters.length];
    size_t moved = 0;
    uint8_t key[16] = {0};
    CCCryptorStatus status = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode,
        key, sizeof(key), NULL, counters.bytes, counters.length, stream.mutableBytes,
        stream.length, &moved);
    if (status != kCCSuccess || moved != stream.length) return nil;
    NSMutableData *sealed = [plain mutableCopy];
    uint8_t *destination = sealed.mutableBytes;
    const uint8_t *source = stream.bytes;
    for (NSUInteger i = 0; i < sealed.length; i++) destination[i] ^= source[i];
    return sealed;
}

static NSData *fragment(BOOL encrypted, BOOL dataOffset, BOOL sampleSizes,
                        BOOL sampleFields, uint32_t defaultDuration, uint32_t sequence) {
    NSData *a = frame(0x20), *b = frame(0x40);
    NSData *payloadA = encrypted ? encryptFrame(a, 1) : a;
    NSData *payloadB = encrypted ? encryptFrame(b, 2) : b;
    NSMutableData *payload = [NSMutableData dataWithData:payloadA];
    [payload appendData:payloadB];
    if (!encrypted) {
        const uint8_t padding[] = {0x91, 0x82, 0x73};
        [payload appendBytes:padding length:sizeof(padding)];
    }

    uint32_t flags = (dataOffset ? 1 : 0) | (sampleSizes ? 0x200 : 0) |
        (sampleFields ? 0x100 | 0x400 | 0x800 : 0);
    NSData *(^makeMoof)(uint32_t) = ^NSData *(uint32_t offset) {
        NSMutableData *trunBody = [NSMutableData dataWithLength:8];
        uint8_t *trun = trunBody.mutableBytes;
        trun[1] = (uint8_t)(flags >> 16);
        trun[2] = (uint8_t)(flags >> 8);
        trun[3] = (uint8_t)flags;
        trun[7] = 2;
        if (dataOffset) append32(trunBody, offset);
        for (NSUInteger i = 0; i < 2; i++) {
            if (sampleFields) append32(trunBody, 512);
            if (sampleSizes) append32(trunBody, 32);
            if (sampleFields) {
                append32(trunBody, 0);
                append32(trunBody, 0);
            }
        }
        NSMutableData *trafBody = [NSMutableData data];
        NSMutableData *tfhdBody = [NSMutableData dataWithLength:8];
        ((uint8_t *)tfhdBody.mutableBytes)[7] = 1;
        [trafBody appendData:box("tfhd", tfhdBody)];
        [trafBody appendData:box("trun", trunBody)];
        NSMutableData *tfdtBody = [NSMutableData dataWithLength:8];
        [trafBody appendData:box("tfdt", tfdtBody)];
        if (encrypted) {
            NSMutableData *sencBody = [NSMutableData dataWithLength:8];
            ((uint8_t *)sencBody.mutableBytes)[7] = 2;
            append64(sencBody, 1);
            append64(sencBody, 2);
            [trafBody appendData:box("senc", sencBody)];
        }
        NSMutableData *moofBody = [NSMutableData data];
        NSMutableData *mfhdBody = [NSMutableData dataWithLength:8];
        ((uint8_t *)mfhdBody.mutableBytes)[7] = (uint8_t)sequence;
        [moofBody appendData:box("mfhd", mfhdBody)];
        [moofBody appendData:box("traf", trafBody)];
        return box("moof", moofBody);
    };

    NSData *placeholder = makeMoof(0);
    NSData *moof = dataOffset ? makeMoof((uint32_t)placeholder.length + 8) : placeholder;
    NSMutableData *file = [NSMutableData dataWithData:movie(defaultDuration)];
    [file appendData:moof];
    [file appendData:box("mdat", payload)];
    return file;
}

static uint32_t u32(const uint8_t *bytes) {
    return ((uint32_t)bytes[0] << 24) | ((uint32_t)bytes[1] << 16) |
           ((uint32_t)bytes[2] << 8) | bytes[3];
}

static NSUInteger matchingFramePayloads(NSData *data, NSData *a, NSData *b) {
    const uint8_t *bytes = data.bytes;
    NSUInteger matches = 0;
    for (NSUInteger i = 0; i + 8 <= data.length; i++) {
        if (memcmp(bytes + i + 4, "mdat", 4) != 0) continue;
        uint32_t size = u32(bytes + i);
        if (size != 8 + a.length + b.length || i + size > data.length) continue;
        NSData *payload = [data subdataWithRange:NSMakeRange(i + 8, size - 8)];
        NSMutableData *expected = [a mutableCopy];
        [expected appendData:b];
        if ([payload isEqualToData:expected]) matches++;
    }
    return matches;
}

static BOOL secondDecodeTimeIs(NSData *data, uint32_t expected) {
    const uint8_t *bytes = data.bytes;
    NSUInteger found = 0;
    for (NSUInteger i = 0; i + 16 <= data.length; i++) {
        if (memcmp(bytes + i + 4, "tfdt", 4) != 0) continue;
        if (++found == 2) return u32(bytes + i + 12) == expected;
    }
    return NO;
}

// --- FLAC fixtures ----------------------------------------------------------------------

static uint8_t fixtureCRC8(uint8_t crc, uint8_t byte) {
    crc ^= byte;
    for (int i = 0; i < 8; i++)
        crc = (crc & 0x80) ? (uint8_t)((crc << 1) ^ 0x07) : (uint8_t)(crc << 1);
    return crc;
}

static uint16_t fixtureCRC16(uint16_t crc, uint8_t byte) {
    crc ^= (uint16_t)byte << 8;
    for (int i = 0; i < 8; i++)
        crc = (crc & 0x8000) ? (uint16_t)((crc << 1) ^ 0x8005) : (uint16_t)(crc << 1);
    return crc;
}

// A 32-byte FLAC frame: the six-byte header (192-sample blocks, 44.1 kHz, mono, 16-bit) with
// its CRC-8, filler, then the frame's CRC-16 footer.
static NSData *flacFrame(uint8_t marker) {
    NSMutableData *data = [NSMutableData dataWithLength:32];
    uint8_t *bytes = data.mutableBytes;
    bytes[0] = 0xff; bytes[1] = 0xf8; bytes[2] = 0x19; bytes[3] = 0x18; bytes[4] = 0x00;
    uint8_t crc = 0;
    for (int i = 0; i < 5; i++) crc = fixtureCRC8(crc, bytes[i]);
    bytes[5] = crc;
    uint32_t state = 0x9e3779b9u ^ marker;
    for (NSUInteger i = 6; i < 30; i++) {
        state = state * 1664525u + 1013904223u;
        bytes[i] = (uint8_t)(state >> 24) ^ marker;
    }
    uint16_t crc16 = 0;
    for (NSUInteger i = 0; i < 30; i++) crc16 = fixtureCRC16(crc16, bytes[i]);
    bytes[30] = (uint8_t)(crc16 >> 8);
    bytes[31] = (uint8_t)crc16;
    return data;
}

// A FLAC frame whose two-byte UTF-8 frame number pushes the optional block-size and
// sample-rate fields past the fixed header positions. That is what a frame-number
// rollover in a real stream looks like, and where the old parser read the wrong bytes.
static NSData *flacShiftedFrame(uint8_t marker, uint16_t blockSamples, uint16_t rate) {
    NSMutableData *data = [NSMutableData dataWithLength:48];
    uint8_t *bytes = data.mutableBytes;
    bytes[0] = 0xff; bytes[1] = 0xf8; bytes[2] = 0x7d; bytes[3] = 0x18;  // 16-bit block, 16-bit Hz rate
    bytes[4] = 0xc0; bytes[5] = 0x80;                                   // two-byte frame number
    bytes[6] = (uint8_t)((blockSamples - 1) >> 8);
    bytes[7] = (uint8_t)(blockSamples - 1);
    bytes[8] = (uint8_t)(rate >> 8);
    bytes[9] = (uint8_t)rate;
    uint8_t crc = 0;
    for (int i = 0; i < 10; i++) crc = fixtureCRC8(crc, bytes[i]);
    bytes[10] = crc;
    uint32_t state = 0x9e3779b9u ^ marker;
    for (NSUInteger i = 11; i < 46; i++) {
        state = state * 1664525u + 1013904223u;
        bytes[i] = (uint8_t)(state >> 24) ^ marker;
    }
    uint16_t crc16 = 0;
    for (NSUInteger i = 0; i < 46; i++) crc16 = fixtureCRC16(crc16, bytes[i]);
    bytes[46] = (uint8_t)(crc16 >> 8);
    bytes[47] = (uint8_t)crc16;
    return data;
}

static NSData *tencV0(uint8_t ivSize) {
    NSMutableData *body = [NSMutableData dataWithLength:22];
    uint8_t *bytes = body.mutableBytes;
    bytes[0] = 0;        // version
    bytes[4] = 0;        // reserved
    bytes[21] = ivSize;  // default KID stays zero; default IV size last
    return box("tenc", body);
}

// A moov whose stsd carries only the sealed entry: the original codec lives in its frma.
static NSData *sealedMovie(uint32_t defaultDuration) {
    NSMutableData *entryBody = [NSMutableData dataWithLength:28];
    uint8_t *fixed = entryBody.mutableBytes;
    fixed[17] = 2;                        // channelcount
    fixed[19] = 16;                       // samplesize
    fixed[24] = (uint8_t)(44100 >> 8);    // samplerate 16.16
    fixed[25] = (uint8_t)44100;
    NSMutableData *sinfBody = [NSMutableData data];
    [sinfBody appendData:box("frma", [NSData dataWithBytes:"fLaC" length:4])];
    [sinfBody appendData:box("schi", tencV0(8))];
    NSMutableData *encaBody = [entryBody mutableCopy];
    [encaBody appendData:box("sinf", sinfBody)];
    NSMutableData *stsdBody = [NSMutableData dataWithLength:8];
    uint8_t *header = stsdBody.mutableBytes;
    header[7] = 1;
    [stsdBody appendData:box("enca", encaBody)];
    return box("moov", box("stsd", stsdBody));
}

static NSData *tencV1(uint8_t ivSize) {
    NSMutableData *body = [NSMutableData dataWithLength:24];
    uint8_t *bytes = body.mutableBytes;
    bytes[0] = 1;    // version
    bytes[4] = 1;    // isEncrypted
    bytes[5] = ivSize;
    return box("tenc", body);
}

static NSData *movieFor(const char *plainFourcc, uint32_t defaultDuration, NSData *tenc) {
    NSData *encaBody = tenc ? box("sinf", box("schi", tenc)) : [NSData data];
    NSMutableData *stsdBody = [NSMutableData dataWithLength:8];
    uint8_t *header = stsdBody.mutableBytes;
    header[7] = 2;
    [stsdBody appendData:box("enca", encaBody)];
    [stsdBody appendData:box(plainFourcc, [NSData data])];
    NSData *stsd = box("stsd", stsdBody);

    NSMutableData *trexBody = [NSMutableData dataWithLength:24];
    uint8_t *trex = trexBody.mutableBytes;
    trex[7] = 1;
    trex[11] = 1;
    trex[12] = (uint8_t)(defaultDuration >> 24);
    trex[13] = (uint8_t)(defaultDuration >> 16);
    trex[14] = (uint8_t)(defaultDuration >> 8);
    trex[15] = (uint8_t)defaultDuration;
    NSData *mvex = box("mvex", box("trex", trexBody));
    NSMutableData *moovBody = [NSMutableData dataWithData:stsd];
    [moovBody appendData:mvex];
    return box("moov", moovBody);
}

// The sample's counter IV: an eight-byte template gives the counter's high half, a sixteen-byte
// one the whole big-endian counter; the sample's index counts up from the base.
static NSData *sencIV(NSData *template, uint64_t index) {
    NSMutableData *iv = [NSMutableData data];
    if (template.length == 8) {
        append64(iv, index);
        return iv;
    }
    uint8_t counter[16];
    memcpy(counter, template.bytes, 16);
    uint64_t add = index;
    unsigned carry = 0;
    for (int i = 15; i >= 0; i--) {
        unsigned byte = counter[i] + (uint8_t)(add & 0xff) + carry;
        counter[i] = (uint8_t)byte;
        carry = byte >> 8;
        add >>= 8;
    }
    [iv appendBytes:counter length:16];
    return iv;
}

static NSData *sealFrame(NSData *plain, NSData *iv) {
    uint32_t blocks = (uint32_t)((plain.length + 15) / 16);
    NSMutableData *counters = [NSMutableData data];
    for (uint32_t block = 0; block < blocks; block++) {
        if (iv.length == 8) {
            [counters appendData:iv];       // the counter's high half
            append64(counters, block);      // the block index underneath
        } else {
            [counters appendData:sencIV(iv, block)];
        }
    }
    NSMutableData *stream = [NSMutableData dataWithLength:counters.length];
    size_t moved = 0;
    uint8_t key[16] = {0};
    CCCryptorStatus status = CCCrypt(kCCEncrypt, kCCAlgorithmAES, kCCOptionECBMode,
        key, sizeof(key), NULL, counters.bytes, counters.length, stream.mutableBytes,
        stream.length, &moved);
    if (status != kCCSuccess || moved != stream.length) return nil;
    NSMutableData *sealed = [plain mutableCopy];
    uint8_t *destination = sealed.mutableBytes;
    const uint8_t *source = stream.bytes;
    for (NSUInteger i = 0; i < sealed.length; i++) destination[i] ^= source[i];
    return sealed;
}

static NSData *flacFragment(NSArray<NSData *> *frames, BOOL encrypted, NSData *ivTemplate,
                            uint64_t ivBase, BOOL declaredSizes, NSData *padding,
                            uint32_t sequence) {
    NSMutableData *payload = [NSMutableData data];
    for (NSUInteger i = 0; i < frames.count; i++) {
        NSData *frame = frames[i];
        [payload appendData:encrypted ? sealFrame(frame, sencIV(ivTemplate, ivBase + i)) : frame];
    }
    if (padding) [payload appendData:padding];

    uint32_t flags = 1 | (declaredSizes ? 0x200 : 0);
    NSData *(^makeMoof)(uint32_t) = ^NSData *(uint32_t offset) {
        NSMutableData *trunBody = [NSMutableData dataWithLength:8];
        uint8_t *trun = trunBody.mutableBytes;
        trun[1] = (uint8_t)(flags >> 16);
        trun[2] = (uint8_t)(flags >> 8);
        trun[3] = (uint8_t)flags;
        trun[7] = (uint8_t)frames.count;
        append32(trunBody, offset);
        if (declaredSizes)
            for (NSData *frame in frames) append32(trunBody, (uint32_t)frame.length);
        NSMutableData *trafBody = [NSMutableData data];
        NSMutableData *tfhdBody = [NSMutableData dataWithLength:8];
        ((uint8_t *)tfhdBody.mutableBytes)[7] = 1;  // track id 1
        [trafBody appendData:box("tfhd", tfhdBody)];
        [trafBody appendData:box("trun", trunBody)];
        [trafBody appendData:box("tfdt", [NSMutableData dataWithLength:8])];
        if (encrypted) {
            NSMutableData *sencBody = [NSMutableData dataWithLength:8];
            ((uint8_t *)sencBody.mutableBytes)[7] = (uint8_t)frames.count;
            for (NSUInteger i = 0; i < frames.count; i++)
                [sencBody appendData:sencIV(ivTemplate, ivBase + i)];
            [trafBody appendData:box("senc", sencBody)];
        }
        NSMutableData *moofBody = [NSMutableData data];
        NSMutableData *mfhdBody = [NSMutableData dataWithLength:8];
        ((uint8_t *)mfhdBody.mutableBytes)[7] = (uint8_t)sequence;
        [moofBody appendData:box("mfhd", mfhdBody)];
        [moofBody appendData:box("traf", trafBody)];
        return box("moof", moofBody);
    };
    NSData *placeholder = makeMoof(0);
    NSData *moof = makeMoof((uint32_t)(placeholder.length + 8));
    NSMutableData *file = [NSMutableData dataWithData:moof];
    [file appendData:box("mdat", payload)];
    return file;
}

static NSData *mdatPayload(NSData *data) {
    const uint8_t *bytes = data.bytes;
    for (NSUInteger i = 0; i + 8 <= data.length; i++) {
        if (memcmp(bytes + i + 4, "mdat", 4) != 0) continue;
        uint32_t size = u32(bytes + i);
        if (size < 8 || i + size > data.length) continue;
        return [data subdataWithRange:NSMakeRange(i + 8, size - 8)];
    }
    return nil;
}

static NSData *findBoxNamed(NSData *data, const char *name) {
    const uint8_t *bytes = data.bytes;
    NSUInteger length = data.length;
    // bodies may start with fullbox fields (8 bytes) or sample-entry fields (28) before boxes
    for (NSUInteger start = 0; start <= 28 && start <= length; start += start == 0 ? 8 : 20) {
        NSUInteger offset = start;
        while (offset + 8 <= length) {
            uint32_t size = u32(bytes + offset);
            if (size < 8 || offset + size > length) break;
            if (memcmp(bytes + offset + 4, name, 4) == 0)
                return [data subdataWithRange:NSMakeRange(offset, size)];
            NSData *nested = findBoxNamed(
                [data subdataWithRange:NSMakeRange(offset + 8, size - 8)], name);
            if (nested) return nested;
            offset += size;
        }
    }
    return nil;
}

static BOOL trexDurationIs(NSData *data, uint32_t expected) {
    NSData *box = findBoxNamed(data, "trex");
    if (!box || box.length < 24) return NO;
    return u32(box.bytes + 20) == expected;
}

// The unwrapped stream: the fLaC marker, a STREAMINFO block (block size, then rate, channels,
// width and total samples packed), an optional seek table, then the frames.
static BOOL flacSays(NSData *data, uint32_t block, uint32_t rate, uint32_t channels,
                     uint32_t bits, uint64_t total) {
    if (data.length < 42 || memcmp(data.bytes, "fLaC", 4) != 0) return NO;
    const uint8_t *b = data.bytes;
    if (memcmp(b + 4, "\x00\x00\x00\x22", 4) != 0) return NO;
    if (memcmp(b + 42, "\x83", 1) != 0) return NO;  // the seek table follows, last block
    uint32_t gotBlock = (uint32_t)((b[8] << 8) | b[9]);
    uint64_t packed = 0;
    for (int i = 0; i < 8; i++) packed = (packed << 8) | b[18 + i];
    return gotBlock == block && (uint32_t)(packed >> 44) == rate
        && (uint32_t)((packed >> 41) & 7) + 1 == channels
        && (uint32_t)((packed >> 36) & 0x1f) + 1 == bits
        && (packed & 0xfffffffffULL) == total;
}

static NSData *flacFrames(NSData *data) {
    if (data.length < 46 || memcmp(data.bytes, "fLaC", 4) != 0) return nil;
    const uint8_t *b = data.bytes;
    NSUInteger at = 8 + 34;
    while (at + 4 <= data.length) {
        uint32_t len = ((uint32_t)b[at + 1] << 16) | ((uint32_t)b[at + 2] << 8) | b[at + 3];
        BOOL last = (b[at] & 0x80) != 0;
        at += 4 + len;
        if (last) break;
    }
    return at <= data.length ? [data subdataWithRange:NSMakeRange(at, data.length - at)] : nil;
}

int main(void) {
    @autoreleasepool {
        NSError *error = nil;
        NSString *key = @"00000000000000000000000000000000";
        NSData *plain = fragment(NO, NO, NO, NO, 1024, 1);
        REQUIRE(SGExternalDecryptCENC(plain, key, 0, &error) != nil && error == nil);

        NSData *sized = fragment(NO, YES, YES, YES, 1024, 1);
        REQUIRE(SGExternalDecryptCENC(sized, key, 0, &error) != nil && error == nil);

        NSData *header = movie(1024);
        NSMutableData *encrypted = [header mutableCopy];
        NSData *first = fragment(YES, YES, YES, YES, 1024, 1);
        [encrypted appendData:[first subdataWithRange:
            NSMakeRange(header.length, first.length - header.length)]];
        NSData *second = fragment(YES, NO, NO, NO, 1024, 2);
        [encrypted appendData:[second subdataWithRange:
            NSMakeRange(header.length, second.length - header.length)]];
        NSData *third = fragment(NO, NO, NO, NO, 1024, 3);
        [encrypted appendData:[third subdataWithRange:
            NSMakeRange(header.length, third.length - header.length)]];
        NSData *clear = SGExternalDecryptCENC(encrypted, key, 0, &error);
        REQUIRE(clear != nil && error == nil);
        REQUIRE(matchingFramePayloads(clear, frame(0x20), frame(0x40)) == 3);
        REQUIRE(secondDecodeTimeIs(clear, 1024));

        // FLAC, declared sizes: each frame unseals through its own eight-byte counter stream
        NSData *flacA = flacFrame(0x11), *flacB = flacFrame(0x22), *flacC = flacFrame(0x33);
        NSData *eightIV = [NSMutableData dataWithLength:8];
        NSMutableData *expected = [flacA mutableCopy];
        [expected appendData:flacB];

        NSMutableData *flacSized = [movieFor("fLaC", 4096, nil) mutableCopy];
        [flacSized appendData:flacFragment(@[flacA, flacB], YES, eightIV, 1, YES, nil, 1)];
        NSData *sizedClear = SGExternalDecryptCENC(flacSized, key, 0, &error);
        REQUIRE(sizedClear != nil && error == nil);
        REQUIRE(flacSays(sizedClear, 192, 44100, 2, 16, 384));
        REQUIRE([flacFrames(sizedClear) isEqualToData:expected]);

        // frames without declared sizes are found by CRC-16 footer + the next sample's sync,
        // and the fragment's padding stays out
        NSData *pad = [[NSData alloc] initWithBytes:"\x01\x02\x03" length:3];
        NSMutableData *flacScan = [movieFor("fLaC", 4096, nil) mutableCopy];
        [flacScan appendData:flacFragment(@[flacA, flacB, flacC], YES, eightIV, 100, NO, pad, 1)];
        NSData *scanClear = SGExternalDecryptCENC(flacScan, key, 0, &error);
        REQUIRE(scanClear != nil && error == nil);
        NSMutableData *scanExpected = [expected mutableCopy];
        [scanExpected appendData:flacC];
        REQUIRE(flacSays(scanClear, 192, 44100, 2, 16, 576));
        REQUIRE([flacFrames(scanClear) isEqualToData:scanExpected]);

        // plain fragments unwrap without decryption
        NSData *pad5 = [[NSData alloc] initWithBytes:"\x09\x09\x09\x09\x09" length:5];
        NSMutableData *flacPlain = [movieFor("fLaC", 4096, nil) mutableCopy];
        [flacPlain appendData:flacFragment(@[flacA, flacB], NO, nil, 0, YES, pad5, 1)];
        NSData *plainClear = SGExternalDecryptCENC(flacPlain, key, 0, &error);
        REQUIRE(plainClear != nil && error == nil);
        REQUIRE([flacFrames(plainClear) isEqualToData:expected]);

        // a sixteen-byte tenc counter covers the whole 128 bits, the index carrying upward
        NSMutableData *flacWide = [movieFor("fLaC", 4096, tencV1(16)) mutableCopy];
        NSMutableData *wideIV = [NSMutableData dataWithLength:16];
        ((uint8_t *)wideIV.mutableBytes)[0] = 0xa0;
        [flacWide appendData:flacFragment(@[flacA, flacB], YES, wideIV, 7, YES, nil, 1)];
        NSData *wideClear = SGExternalDecryptCENC(flacWide, key, 0, &error);
        REQUIRE(wideClear != nil && error == nil);
        REQUIRE([flacFrames(wideClear) isEqualToData:expected]);

        // a frame number spanning two UTF-8 bytes moves the optional block-size and rate
        // fields; STREAMINFO must read the shifted values, not the fixed header offsets
        NSData *shiftA = flacShiftedFrame(0x44, 680, 48000);
        NSData *shiftB = flacShiftedFrame(0x55, 1024, 48000);
        NSMutableData *flacShifted = [movieFor("fLaC", 4096, nil) mutableCopy];
        [flacShifted appendData:flacFragment(@[shiftA, shiftB], NO, nil, 0, YES, nil, 1)];
        NSData *shiftedClear = SGExternalDecryptCENC(flacShifted, key, 0, &error);
        REQUIRE(shiftedClear != nil && error == nil);
        REQUIRE(flacSays(shiftedClear, 680, 48000, 2, 16, 1704));
        NSMutableData *shiftExpected = [shiftA mutableCopy];
        [shiftExpected appendData:shiftB];
        REQUIRE([flacFrames(shiftedClear) isEqualToData:shiftExpected]);

        // an EC-3 trex whose default duration the muxer left at zero is repaired
        NSData *header0 = movie(0);
        NSMutableData *ec3ZeroTrex = [header0 mutableCopy];
        NSData *first0 = fragment(YES, YES, YES, YES, 1024, 1);
        [ec3ZeroTrex appendData:[first0 subdataWithRange:
            NSMakeRange(header0.length, first0.length - header0.length)]];
        NSData *ec3ZeroClear = SGExternalDecryptCENC(ec3ZeroTrex, key, 0, &error);
        REQUIRE(ec3ZeroClear != nil && error == nil);
        REQUIRE(trexDurationIs(ec3ZeroClear, 1536));

        // a sealed-only stsd (frma names the codec) still unseals into the native stream
        NSMutableData *onlySealed = [sealedMovie(0) mutableCopy];
        [onlySealed appendData:flacFragment(@[flacA, flacB], YES, eightIV, 1, YES, nil, 1)];
        NSData *onlyClear = SGExternalDecryptCENC(onlySealed, key, 0, &error);
        REQUIRE(onlyClear != nil && error == nil);
        REQUIRE(flacSays(onlyClear, 192, 44100, 2, 16, 384));
        REQUIRE([flacFrames(onlyClear) isEqualToData:expected]);
    }
    return 0;
}
