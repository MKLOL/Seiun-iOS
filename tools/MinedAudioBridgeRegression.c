// Feed PCM directly to the same callbacks used by the silent VLC decoder.
// Compile with the production bridge, -DSEIUN_PCM_TEST and its include directory.
#include "MinedAudioBridge.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>

typedef void (*Pre)(void *, uint8_t **, size_t);
typedef void (*Post)(void *, uint8_t *, unsigned, unsigned, unsigned, unsigned, size_t, int64_t);

static void samples(HMPCMBuffer *buffer, unsigned rate, unsigned count, int64_t pts, int16_t tag) {
    size_t size = (size_t)count * 2 * sizeof(int16_t);
    uint8_t *bytes = NULL;
    ((Pre)HMPCMPrerenderAddress())(buffer, &bytes, size);
    if (size) {
        assert(bytes);
        int16_t *pcm = (int16_t *)bytes;
        for (unsigned i = 0; i < count; i++) {
            pcm[i * 2] = tag;
            pcm[i * 2 + 1] = -tag;
        }
    }
    ((Post)HMPCMPostrenderAddress())(buffer, bytes, 2, rate, count, 16, size, pts);
}

static void checkFrames(const int16_t *pcm, size_t start, size_t end, int16_t tag) {
    assert(pcm);
    for (size_t i = start; i < end; i++) {
        assert(pcm[i * 2] == tag && pcm[i * 2 + 1] == -tag);
    }
}

static void boundsAndFormats(void) {
    assert(!HMPCMCreate(0, 60.01, false));
    assert(!HMPCMCreate(-1, 1, false));
    assert(!HMPCMCreate(1, 1, false));
    assert(!HMPCMCreate(NAN, 1, false));
    assert(!HMPCMCreate(0, INFINITY, false));

    HMPCMBuffer *empty = HMPCMCreate(0, 1, false);
    samples(empty, 48000, 0, INT64_MIN, 0);
    HMPCMStatus status = HMPCMGetStatus(empty);
    assert(!status.failed && status.sampleRate == 0 && status.coveredFrames == 0);
    assert(!HMPCMValidatedSamples(empty));
    HMPCMDestroy(empty);

    const unsigned rates[] = {8000, 44100, 48000, 96000, 192000};
    for (size_t i = 0; i < sizeof(rates) / sizeof(*rates); i++) {
        unsigned rate = rates[i], count = rate / 50;
        HMPCMBuffer *buffer = HMPCMCreate(0, 0.02, false);
        samples(buffer, rate, count, 0, 1);
        status = HMPCMGetStatus(buffer);
        assert(status.sampleRate == rate && status.frames == count);
        assert(status.coveredFrames == count && status.reachedEnd && !status.failed);
        assert(status.firstCoveredFrame == 0 && status.lastCoveredFrame == count - 1);
        checkFrames(HMPCMValidatedSamples(buffer), 0, count, 1);
        HMPCMDestroy(buffer);
    }
    const unsigned invalidRates[] = {0, 7999, 192001};
    for (size_t i = 0; i < sizeof(invalidRates) / sizeof(*invalidRates); i++) {
        HMPCMBuffer *buffer = HMPCMCreate(0, 1, false);
        samples(buffer, invalidRates[i], 1, 0, 1);
        status = HMPCMGetStatus(buffer);
        assert(status.failed && status.frames == 0);
        assert(!HMPCMValidatedSamples(buffer));
        HMPCMDestroy(buffer);
    }
    HMPCMBuffer *changed = HMPCMCreate(0, 1, false);
    samples(changed, 44100, 1, 0, 1);
    samples(changed, 48000, 1, 1, 2);
    assert(HMPCMGetStatus(changed).failed);
    assert(!HMPCMValidatedSamples(changed));
    HMPCMDestroy(changed);

    HMPCMBuffer *maximum = HMPCMCreate(0, 60, false);
    samples(maximum, 192000, 1, 0, 1);
    assert(HMPCMGetStatus(maximum).frames == 60 * 192000);
    HMPCMDestroy(maximum);
}

static void streamOrigin(void) {
    // AAC starts 22 ms after movie time zero. A clip starting at 10 ms
    // needs 12 ms of silence before the first decoded sample.
    HMPCMBuffer *leading = HMPCMCreate(0.01, 0.11, false);
    samples(leading, 48000, 4224, 22000, 1);
    HMPCMStatus status = HMPCMGetStatus(leading);
    assert(status.firstPTS == 22000 && status.coveredFrames == status.frames);
    const int16_t *pcm = HMPCMValidatedSamples(leading);
    checkFrames(pcm, 0, 576, 0);
    checkFrames(pcm, 576, 4800, 1);
    HMPCMDestroy(leading);

    // Cut off the negative-time part of an Opus packet without moving
    // the following packet or replacing the first 10 ms with silence.
    HMPCMBuffer *preroll = HMPCMCreate(0, 0.1, false);
    samples(preroll, 48000, 960, -10000, 1);
    samples(preroll, 48000, 4320, 10000, 2);
    status = HMPCMGetStatus(preroll);
    assert(status.firstPTS == -10000 && status.coveredFrames == 4800 && !status.failed);
    pcm = HMPCMValidatedSamples(preroll);
    checkFrames(pcm, 0, 480, 1);
    checkFrames(pcm, 480, 4800, 2);
    HMPCMDestroy(preroll);

    HMPCMBuffer *invalidPTS = HMPCMCreate(0, 1, false);
    samples(invalidPTS, 48000, 1, -1000001, 1);
    assert(HMPCMGetStatus(invalidPTS).failed);
    assert(!HMPCMValidatedSamples(invalidPTS));
    HMPCMDestroy(invalidPTS);
}

static void flacLookahead(void) {
    // Same clock, different block lengths. Only FLAC carries the next PTS.
    const unsigned blocks[] = {1024, 4608};
    for (size_t i = 0; i < 2; i++) {
        unsigned block = blocks[i];
        double seconds = block / 48000.0;
        HMPCMBuffer *buffer = HMPCMCreate(0, 2.5 * seconds, true);
        samples(buffer, 48000, block, llround(seconds * 1000000), 1);
        samples(buffer, 48000, block, llround(seconds * 2000000), 2);
        samples(buffer, 48000, block / 2, llround(seconds * 3000000), 3);
        const int16_t *pcm = HMPCMValidatedSamples(buffer);
        checkFrames(pcm, 0, block, 1);
        checkFrames(pcm, block, 2 * block, 2);
        checkFrames(pcm, 2 * block, 2 * block + block / 2, 3);
        HMPCMDestroy(buffer);
    }
}

static void repeatedPacket(void) {
    // 1024 frames at 44.1 kHz last ~23.22 ms. Later timestamps are
    // rounded to milliseconds. A repeated packet must leave all later tags in place.
    HMPCMBuffer *buffer = HMPCMCreate(0, 4096.0 / 44100, false);
    samples(buffer, 44100, 1024, 0, 1);
    samples(buffer, 44100, 1024, 23000, 2);
    samples(buffer, 44100, 1024, 23000, 2);
    samples(buffer, 44100, 1024, 46000, 3);
    samples(buffer, 44100, 1024, 70000, 4);
    const int16_t *pcm = HMPCMValidatedSamples(buffer);
    assert(HMPCMGetStatus(buffer).coveredFrames == 4096);
    for (size_t i = 0; i < 4; i++) {
        checkFrames(pcm, i * 1024, (i + 1) * 1024, (int16_t)(i + 1));
    }
    HMPCMDestroy(buffer);
}

static void seekAndClip(void) {
    // Decode from an earlier keyframe and run past the requested end.
    HMPCMBuffer *buffer = HMPCMCreate(3600.01, 3600.09, false);
    samples(buffer, 48000, 960, 3599980000LL, 1);
    samples(buffer, 48000, 2400, 3600000000LL, 2);
    samples(buffer, 48000, 2400, 3600050000LL, 3);
    const int16_t *pcm = HMPCMValidatedSamples(buffer);
    checkFrames(pcm, 0, 1920, 2);
    checkFrames(pcm, 1920, 3840, 3);
    HMPCMDestroy(buffer);
}

static void incomplete(void) {
    HMPCMBuffer *late = HMPCMCreate(2, 2.1, false);
    samples(late, 48000, 3840, 2020000, 1);
    assert(!HMPCMValidatedSamples(late));
    HMPCMDestroy(late);

    HMPCMBuffer *excessive = HMPCMCreate(0, 0.2, false);
    samples(excessive, 48000, 6720, 60000, 1);
    assert(!HMPCMValidatedSamples(excessive));
    HMPCMDestroy(excessive);

    // One missing 20 ms packet in five seconds. Both edges are present
    // and 99.6% of frames are covered, so a percentage check alone misses it.
    HMPCMBuffer *gap = HMPCMCreate(0, 5, false);
    samples(gap, 48000, 96000, 0, 1);
    samples(gap, 48000, 143040, 2020000, 2);
    assert(HMPCMGetStatus(gap).reachedEnd);
    assert(!HMPCMValidatedSamples(gap));
    HMPCMDestroy(gap);

    HMPCMBuffer *tail = HMPCMCreate(0, 0.2, false);
    samples(tail, 48000, 7680, 0, 1);
    assert(!HMPCMValidatedSamples(tail));
    HMPCMDestroy(tail);
}

static void cancellation(void) {
    HMPCMBuffer *buffer = HMPCMCreate(0, 0.02, false);
    samples(buffer, 48000, 960, 0, 1);
    assert(HMPCMValidatedSamples(buffer));
    HMPCMCancel(buffer);
    assert(HMPCMGetStatus(buffer).cancelled);
    assert(!HMPCMValidatedSamples(buffer));
    HMPCMDestroy(buffer);

    // A decoder callback can still complete after a cancellation request.
    buffer = HMPCMCreate(0, 0.02, false);
    uint8_t *bytes = NULL;
    size_t size = 960 * 2 * sizeof(int16_t);
    ((Pre)HMPCMPrerenderAddress())(buffer, &bytes, size);
    assert(bytes);
    HMPCMCancel(buffer);
    ((Post)HMPCMPostrenderAddress())(buffer, bytes, 2, 48000, 960, 16, size, 0);
    assert(HMPCMGetStatus(buffer).coveredFrames == 0);
    assert(!HMPCMValidatedSamples(buffer));
    HMPCMDestroy(buffer);
}

int main(void) {
    boundsAndFormats();
    streamOrigin();
    flacLookahead();
    repeatedPacket();
    seekAndClip();
    incomplete();
    cancellation();
    puts("Sentence audio PCM timing, bounds, coverage and cancellation passed.");
    return 0;
}
