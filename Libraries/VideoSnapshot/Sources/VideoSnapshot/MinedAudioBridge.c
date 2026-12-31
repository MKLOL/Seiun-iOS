// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from the JP Video Viewer native-rate sentence capture (af73d9c8).
#include "MinedAudioBridge.h"
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { HMMinRate = 8000, HMMaxRate = 192000, HMChannels = 2,
       HMMaxSeconds = 60, HMMaxBlockBytes = 1048576,
       HMMaxLeadingSilenceUS = 50000, HMMaxPrerollUS = 1000000 };
struct HMPCMBuffer {
    pthread_mutex_t lock;
    atomic_bool cancelled;
    double start, duration;
    unsigned rate;
    size_t frames, covered, callbacks;
    size_t firstCovered, lastCovered;
    int16_t *pcm;
    uint8_t *coverage;
    bool reachedEnd, failed;
    bool hasPrevious;
    unsigned lastSamples, lookaheadBlocks;
    int64_t nextOffset, firstPTS, lastPTS, lookaheadUS;
};

HMPCMBuffer *HMPCMCreate(double start, double end, unsigned lookaheadBlocks) {
    // Subtracting two absolute times can put an exact minute a few ULPs over the limit.
    if (!isfinite(start) || !isfinite(end) || start < 0 || end <= start ||
        end - start > HMMaxSeconds + 1e-7 || end > 1000000000 || lookaheadBlocks > 2) return NULL;
    HMPCMBuffer *b = calloc(1, sizeof(*b));
    if (!b) return NULL;
    if (pthread_mutex_init(&b->lock, NULL) != 0) { free(b); return NULL; }
    atomic_init(&b->cancelled, false);
    b->start = start; b->duration = end - start; b->lookaheadBlocks = lookaheadBlocks;
    return b;
}

void HMPCMCancel(HMPCMBuffer *b) { if (b) atomic_store(&b->cancelled, true); }
void HMPCMDestroy(HMPCMBuffer *b) {
    if (!b) return;
    pthread_mutex_destroy(&b->lock);
    free(b->pcm); free(b->coverage); free(b);
}
HMPCMStatus HMPCMGetStatus(HMPCMBuffer *b) {
    pthread_mutex_lock(&b->lock);
    HMPCMStatus status = {b->frames, b->covered, b->callbacks, b->reachedEnd,
                         b->failed, atomic_load(&b->cancelled), b->rate,
                         b->firstPTS, b->lastPTS, b->firstCovered, b->lastCovered};
    pthread_mutex_unlock(&b->lock);
    return status;
}

static void prerender(void *opaque, uint8_t **bytes, size_t size) {
    HMPCMBuffer *b = opaque;
    *bytes = NULL;
    if (!atomic_load(&b->cancelled) && size && size <= HMMaxBlockBytes) *bytes = malloc(size);
    // Empty decoder/filter output has no payload to allocate, and is not a failure.
    if (size && !*bytes && !atomic_load(&b->cancelled)) {
        pthread_mutex_lock(&b->lock); b->failed = true; pthread_mutex_unlock(&b->lock);
    }
}
static void postrender(void *opaque, uint8_t *bytes, unsigned channels, unsigned rate,
                       unsigned samples, unsigned bits, size_t size, int64_t pts) {
    HMPCMBuffer *b = opaque;
    pthread_mutex_lock(&b->lock);
    b->callbacks++;
    // A filter may emit no samples while buffering; it has no timestamp span yet.
    if (!samples && !size) { pthread_mutex_unlock(&b->lock); free(bytes); return; }
    if (!atomic_load(&b->cancelled)) {
        if (channels != HMChannels || rate < HMMinRate || rate > HMMaxRate || bits != 16 ||
            size > HMMaxBlockBytes || size != (size_t)samples * HMChannels * sizeof(int16_t) ||
            (size && !bytes) || (b->rate && b->rate != rate) ||
            pts == INT64_MIN || pts < -HMMaxPrerollUS || pts > INT64_C(1000000000000000)) {
            b->failed = true;
        } else if (samples && !b->failed) {
            // Preserve the decoder's native rate until after timestamp slicing. VLC's
            // resampled blocks retain input PTS but can have different output lengths,
            // which would create false holes or overlaps in this timestamp ledger.
            if (!b->rate) {
                size_t frames = (size_t)llround(b->duration * rate);
                if (!frames || frames > HMMaxSeconds * HMMaxRate) {
                    b->failed = true;
                } else {
                    b->pcm = calloc(frames * HMChannels, sizeof(int16_t));
                    b->coverage = calloc(frames, 1);
                    b->failed = !b->pcm || !b->coverage;
                    b->frames = frames; b->rate = rate; b->firstPTS = pts;
                    // The pinned VLC packetizers timestamp FLAC one block
                    // ahead and MPEG audio two. Keep the first block size
                    // even when the last packet is shorter.
                    b->lookaheadUS = llround((double)samples * b->lookaheadBlocks * 1000000.0 / rate);
                }
            }
            if (b->failed) { pthread_mutex_unlock(&b->lock); free(bytes); return; }
            // Repeated packets have the original (possibly rounded) PTS. A second
            // placement after rounding can overwrite the tail of the prior packet.
            if (b->hasPrevious && pts == b->lastPTS && samples == b->lastSamples) {
                pthread_mutex_unlock(&b->lock); free(bytes); return;
            }
            b->lastPTS = pts; b->lastSamples = samples;
            pts -= b->lookaheadUS;
            // smem preserves media PTS even when the demuxer seeks to earlier packets.
            // Negative codec preroll (bounded to one second) is valid. Place samples
            // by timestamp and clip before the requested start, so preroll and gaps cannot
            // silently move the sentence's start or grow the capture without bound.
            int64_t offset = llround(((double)pts / 1000000.0 - b->start) * b->rate);
            // Near the movie's origin we decode from zero (see HMVLCExportCreate),
            // so the first PCM timestamp reveals the stream's actual initial offset,
            // not a seek gap. AAC commonly starts one encoded frame after video.
            // Preserve only this bounded initial silence; never fill internal gaps,
            // missing tails, or late decoder starts elsewhere in the movie.
            if (!b->hasPrevious && b->start <= HMMaxLeadingSilenceUS / 1000000.0 &&
                pts <= HMMaxLeadingSilenceUS && offset > 0 && offset < (int64_t)b->frames) {
                memset(b->coverage, 1, (size_t)offset);
                b->covered = (size_t)offset;
                b->firstCovered = 0; b->lastCovered = (size_t)offset - 1;
            }
            // Matroska timestamps can round each PCM packet to a millisecond. Keep
            // contiguous packets sample-contiguous instead of creating tiny gaps or
            // overlaps at every boundary. A real discontinuity still follows its PTS.
            if (b->hasPrevious && llabs(offset - b->nextOffset) <= b->rate / 200) offset = b->nextOffset;
            b->hasPrevious = true; b->nextOffset = offset + samples;
            int64_t low = offset < 0 ? -offset : 0;
            int64_t high = (int64_t)b->frames - offset;
            if (high > samples) high = samples;
            if (low < high) {
                size_t destination = (size_t)(offset + low);
                size_t count = (size_t)(high - low);
                if (!b->covered || destination < b->firstCovered) b->firstCovered = destination;
                if (!b->covered || destination + count - 1 > b->lastCovered) b->lastCovered = destination + count - 1;
                memcpy(b->pcm + destination * HMChannels, bytes + low * HMChannels * sizeof(int16_t),
                       count * HMChannels * sizeof(int16_t));
                for (size_t i = destination; i < destination + count; ++i) {
                    if (!b->coverage[i]) { b->coverage[i] = 1; b->covered++; }
                }
            }
            if (offset + samples >= (int64_t)b->frames) b->reachedEnd = true;
        }
    }
    pthread_mutex_unlock(&b->lock);
    free(bytes);
}

uintptr_t HMPCMPrerenderAddress(void) { return (uintptr_t)&prerender; }
uintptr_t HMPCMPostrenderAddress(void) { return (uintptr_t)&postrender; }

const int16_t *HMPCMValidatedSamples(HMPCMBuffer *b, double lead, double tail) {
    // Once the decoder has joined it can no longer write to samples or coverage.
    if (atomic_load(&b->cancelled) || b->failed || !b->covered || !b->pcm || !b->coverage ||
        !isfinite(lead) || !isfinite(tail) || lead < 0 || tail < 0 || lead > 0.5 || tail > 0.5 ||
        lead + tail >= b->duration) return NULL;
    // A separate language track can start after the picture or end before
    // it. Keep the zero-initialized edges only within the optional margins.
    // Missing dialogue and gaps inside the recording still fail validation.
    size_t first = (size_t)llround(lead * b->rate);
    size_t end = b->frames - (size_t)llround(tail * b->rate);
    if (first >= end || b->firstCovered >= end || b->lastCovered < first) return NULL;
    if (first > b->firstCovered) first = b->firstCovered;
    if (end < b->lastCovered + 1) end = b->lastCovered + 1;
    if (b->covered < (end - first) - (end - first) / 200) return NULL;
    // Bound each individual gap too. On a long sentence 0.5% alone can lose a syllable.
    size_t gap = 0;
    for (size_t i = first; i < end; i++) {
        if (b->coverage[i]) gap = 0;
        else if (++gap > b->rate / 200) return NULL;
    }
    return b->pcm;
}

#if !defined(SEIUN_PCM_TEST)
// VLCKit excludes these C headers from its module and their nested includes
// cannot resolve through the framework search path.
// Public libVLC 4.0 API declarations from VLCKit a28 base cecd7211e (LGPL-2.1+).
// Keeping the synchronous C start/release pair together avoids a queued ObjC play
// running after cancellation freed the callback context or the source's file grant.
typedef struct libvlc_instance_t libvlc_instance_t;
typedef struct libvlc_media_t libvlc_media_t;
typedef struct libvlc_media_player_t libvlc_media_player_t;
struct libvlc_media_player_cbs;
extern libvlc_media_t *libvlc_media_new_location(const char *);
extern void libvlc_media_add_option(libvlc_media_t *, const char *);
extern void libvlc_media_release(libvlc_media_t *);
extern libvlc_media_player_t *libvlc_media_player_new(libvlc_instance_t *, const struct libvlc_media_player_cbs *, void *);
extern void libvlc_media_player_set_media(libvlc_media_player_t *, libvlc_media_t *);
extern int libvlc_media_player_play(libvlc_media_player_t *);
// libvlc_state_t is an unsigned enum on the supported Apple targets.
extern unsigned int libvlc_media_player_get_state(libvlc_media_player_t *);
extern int libvlc_media_player_stop_async(libvlc_media_player_t *);
extern void libvlc_media_player_release(libvlc_media_player_t *);

struct HMVLCExport { libvlc_media_player_t *player; };
HMVLCExport *HMVLCExportCreate(void *library, HMPCMBuffer *b, const char *sourceURL,
                              const char *startOption, const char *stopOption, int audioTrack) {
    if (!library || !b || !sourceURL || !startOption || !stopOption) return NULL;
    HMVLCExport *s = calloc(1, sizeof(*s));
    if (!s) return NULL;
    libvlc_media_t *media = libvlc_media_new_location(sourceURL);
    s->player = libvlc_media_player_new(library, NULL, NULL);
    if (!media || !s->player) {
        if (media) libvlc_media_release(media);
        if (s->player) libvlc_media_player_release(s->player);
        free(s); return NULL;
    }
    char chain[512];
    // Use the negative boolean option. VLC treats the presence of time-sync=0
    // as enabling real-time pacing, which stalls long clips until the timeout.
    snprintf(chain, sizeof(chain), ":sout=#transcode{acodec=s16l,channels=2}:smem{audio-prerender-callback=%llu,audio-postrender-callback=%llu,audio-data=%llu,no-time-sync}",
             (unsigned long long)HMPCMPrerenderAddress(), (unsigned long long)HMPCMPostrenderAddress(),
             (unsigned long long)(uintptr_t)b);
    libvlc_media_add_option(media, chain);
    libvlc_media_add_option(media, b->start <= HMMaxLeadingSilenceUS / 1000000.0 ? ":start-time=0" : startOption);
    libvlc_media_add_option(media, stopOption);
    const char *options[] = {":demux=avformat", ":no-sout-video", ":no-sout-spu", ":no-sout-all",
                            ":no-sout-display", ":no-sout-keep", ":no-sub-autodetect-file"};
    for (size_t i = 0; i < sizeof(options) / sizeof(*options); ++i) libvlc_media_add_option(media, options[i]);
    if (audioTrack >= 0) {
        char option[40]; snprintf(option, sizeof(option), ":audio-track=%d", audioTrack);
        libvlc_media_add_option(media, option);
    } else {
        libvlc_media_add_option(media, ":audio-language=ja,jpn,any");
    }
    libvlc_media_player_set_media(s->player, media);
    libvlc_media_release(media);
    return s;
}
int HMVLCExportStart(HMVLCExport *s) { return libvlc_media_player_play(s->player); }
int HMVLCExportState(HMVLCExport *s) { return (int)libvlc_media_player_get_state(s->player); }
void HMVLCExportDestroy(HMVLCExport *s) {
    libvlc_media_player_stop_async(s->player);
    libvlc_media_player_release(s->player);
    free(s);
}

#endif
