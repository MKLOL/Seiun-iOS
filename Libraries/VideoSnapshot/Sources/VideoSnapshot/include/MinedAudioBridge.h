// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from the JP Video Viewer native-rate sentence capture (af73d9c8).
#ifndef SEIUN_MINED_AUDIO_BRIDGE_H
#define SEIUN_MINED_AUDIO_BRIDGE_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct HMPCMBuffer HMPCMBuffer;
typedef struct HMVLCExport HMVLCExport;
typedef struct {
    size_t frames;
    size_t coveredFrames;
    size_t callbackCount;
    bool reachedEnd;
    bool failed;
    bool cancelled;
    // Zero until the first valid nonempty block; capture is bounded to 8–192 kHz.
    unsigned sampleRate;
    // Media PTS in microseconds; valid once sampleRate is nonzero.
    int64_t firstPTS, lastPTS;
    // Inclusive native-rate frame indices; valid when coveredFrames is nonzero.
    size_t firstCoveredFrame, lastCoveredFrame;
} HMPCMStatus;

// The caller retains this buffer until its VLC export player has fully stopped.
HMPCMBuffer *HMPCMCreate(double startSeconds, double endSeconds, unsigned lookaheadBlocks);
void HMPCMCancel(HMPCMBuffer *buffer);
void HMPCMDestroy(HMPCMBuffer *buffer);
HMPCMStatus HMPCMGetStatus(HMPCMBuffer *buffer);
uintptr_t HMPCMPrerenderAddress(void);
uintptr_t HMPCMPostrenderAddress(void);
// Borrowed stereo PCM, interleaved. Call only after destroy has joined the decoder.
// Returns NULL for missing or incomplete audio. Valid until HMPCMDestroy.
const int16_t *HMPCMValidatedSamples(HMPCMBuffer *buffer, double leadSeconds, double tailSeconds);

// Pinned public libVLC API. Start is synchronous (VLCKit's ObjC play is queued).
// Destroy stops and joins the decoder; invoke it on a worker, never the UI thread.
HMVLCExport *HMVLCExportCreate(void *library, HMPCMBuffer *buffer, const char *sourceURL,
                              const char *startOption, const char *stopOption, int audioTrack);
int HMVLCExportStart(HMVLCExport *session);
int HMVLCExportState(HMVLCExport *session);
void HMVLCExportDestroy(HMVLCExport *session);

#ifdef __cplusplus
}
#endif
#endif
