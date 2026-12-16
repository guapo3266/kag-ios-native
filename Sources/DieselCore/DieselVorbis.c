/* Builds stb_vorbis (ThirdParty/stb/stb_vorbis.c, compiled only through this file) and the small
   DieselVorbis API on top of it. */
#if defined(__APPLE__)
#include <alloca.h>
#endif
#include <stdlib.h>
#include <string.h>

#define STB_VORBIS_NO_STDIO
#define STB_VORBIS_NO_PUSHDATA_API
#include "ThirdParty/stb/stb_vorbis.c"

#include "DieselVorbis.h"

struct DieselVorbis {
    stb_vorbis *decoder;
    unsigned char *data;
    int channels;
    int rate;
    long long loopStart;
    long long loopLength;
    long long scriptStart, scriptEnd;
    int playsLeft;
    long long totalFrames;
    long long position;
};

static long long parseComment(const char *comment, const char *key) {
    size_t n = strlen(key);
    size_t i;
    for (i = 0; i < n; ++i) {
        char c = comment[i];
        if (c >= 'a' && c <= 'z') c = (char)(c - 'a' + 'A');
        if (c != key[i]) return -1;
    }
    if (comment[n] != '=') return -1;
    return strtoll(comment + n + 1, NULL, 10);
}

DieselVorbis *dv_open_memory(const unsigned char *data, int length) {
    DieselVorbis *v;
    int error = 0;
    stb_vorbis_info info;
    stb_vorbis_comment comments;
    long long loopEnd = -1;
    int i;
    if (!data || length <= 0) return NULL;
    v = (DieselVorbis *)calloc(1, sizeof(DieselVorbis));
    if (!v) return NULL;
    v->data = (unsigned char *)malloc((size_t)length);
    if (!v->data) {
        free(v);
        return NULL;
    }
    memcpy(v->data, data, (size_t)length);
    v->decoder = stb_vorbis_open_memory(v->data, length, &error, NULL);
    if (!v->decoder) {
        free(v->data);
        free(v);
        return NULL;
    }
    info = stb_vorbis_get_info(v->decoder);
    v->channels = info.channels;
    v->rate = (int)info.sample_rate;
    v->loopStart = -1;
    v->loopLength = -1;
    v->playsLeft = -1;
    v->totalFrames = -1;
    comments = stb_vorbis_get_comment(v->decoder);
    for (i = 0; i < comments.comment_list_length; ++i) {
        const char *c = comments.comment_list[i];
        long long value;
        if (!c) continue;
        if ((value = parseComment(c, "LOOPSTART")) >= 0) v->loopStart = value;
        else if ((value = parseComment(c, "LOOPLENGTH")) >= 0) v->loopLength = value;
        else if ((value = parseComment(c, "LOOPEND")) >= 0) loopEnd = value;
    }
    if (v->loopStart >= 0 && v->loopLength < 0 && loopEnd > v->loopStart) v->loopLength = loopEnd - v->loopStart;
    return v;
}

void dv_close(DieselVorbis *v) {
    if (!v) return;
    if (v->decoder) stb_vorbis_close(v->decoder);
    free(v->data);
    free(v);
}

int dv_channels(const DieselVorbis *v) { return v ? v->channels : 0; }
int dv_sample_rate(const DieselVorbis *v) { return v ? v->rate : 0; }
long long dv_total_frames(DieselVorbis *v) {
    if (!v) return 0;
    if (v->totalFrames < 0) v->totalFrames = (long long)stb_vorbis_stream_length_in_samples(v->decoder);
    return v->totalFrames;
}
long long dv_loop_start(const DieselVorbis *v) { return v ? v->loopStart : -1; }
long long dv_loop_length(const DieselVorbis *v) { return v ? v->loopLength : -1; }

int dv_read(DieselVorbis *v, float *const *channels, int channelCount, int frames) {
    int got;
    if (!v || !channels || channelCount <= 0 || frames <= 0) return 0;
    got = stb_vorbis_get_samples_float(v->decoder, channelCount, (float **)channels, frames);
    if (got > 0) v->position += got;
    return got;
}

int dv_seek(DieselVorbis *v, long long frame) {
    if (!v || frame < 0 || frame > dv_total_frames(v)) return 0;
    if (!stb_vorbis_seek(v->decoder, (unsigned int)frame)) return 0;
    v->position = frame;
    return 1;
}

long long dv_tell(DieselVorbis *v) { return v ? v->position : 0; }

void dv_set_loop(DieselVorbis *v, int count, int startMs, int endMs) {
    if (!v || startMs < 0 || endMs < startMs) return;
    v->playsLeft = count;
    v->scriptStart = (long long)startMs * v->rate / 1000;
    v->scriptEnd = (long long)endMs * v->rate / 1000;
}

int dv_read_looped(DieselVorbis *v, float *const *channels, int channelCount, int frames) {
    long long start, end;
    int filled = 0;
    if (!v || !channels || channelCount < 1 || channelCount > 2 || frames <= 0) return 0;
    end = dv_total_frames(v);
    if (end <= 0) return 0;
    start = 0;
    if (v->playsLeft == 0 || v->playsLeft == 1) return dv_read(v, channels, channelCount, frames);
    if (v->scriptEnd > v->scriptStart && v->scriptStart < end) {
        start = v->scriptStart;
        if (v->scriptEnd < end) end = v->scriptEnd;
    } else if (v->loopStart >= 0 && v->loopStart < end) {
        start = v->loopStart;
        if (v->loopLength > 0 && v->loopLength < end - start) end = start + v->loopLength;
    }
    while (filled < frames) {
        float *dest[2];
        int i, got, next = frames - filled;
        if (v->position >= end) {
            if (v->playsLeft == 1 || !dv_seek(v, start)) break;
            if (v->playsLeft > 1 && --v->playsLeft == 1) end = dv_total_frames(v);
        }
        if (next > end - v->position) next = (int)(end - v->position);
        for (i = 0; i < channelCount; ++i) dest[i] = channels[i] + filled;
        got = dv_read(v, dest, channelCount, next);
        if (got <= 0) break;
        filled += got;
    }
    return filled;
}
