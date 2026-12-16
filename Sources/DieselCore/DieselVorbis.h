/* Plain C wrapper over stb_vorbis (public domain) for the iOS audio layer: decodes Ogg Vorbis
   clips straight from SQPAK01 payloads into deinterleaved float frames (AVAudioPCMBuffer layout)
   and exposes LOOPSTART / LOOPLENGTH comments used by looping BGM. */
#ifndef DIESEL_VORBIS_H
#define DIESEL_VORBIS_H

#ifdef __cplusplus
extern "C" {
#endif

typedef struct DieselVorbis DieselVorbis;

/* Copies `length` bytes; returns NULL when the data is not Ogg Vorbis. */
DieselVorbis *dv_open_memory(const unsigned char *data, int length);
void dv_close(DieselVorbis *v);
int dv_channels(const DieselVorbis *v);
int dv_sample_rate(const DieselVorbis *v);
/* Total length in frames (samples per channel). */
long long dv_total_frames(DieselVorbis *v);
/* Loop region from the LOOPSTART / LOOPLENGTH (or LOOPEND) comments, -1 when absent. */
long long dv_loop_start(const DieselVorbis *v);
long long dv_loop_length(const DieselVorbis *v);
/* Decodes up to `frames` frames into `channelCount` separate float buffers. Returns frames read
   (0 at the end of the stream). */
int dv_read(DieselVorbis *v, float *const *channels, int channelCount, int frames);
/* Script overrides in milliseconds. A zero interval uses stream tags. A negative
   count loops forever and a positive count includes the initial play. */
void dv_set_loop(DieselVorbis *v, int count, int startMs, int endMs);
/* Playback mixer (mono/stereo). Wraps at the tagged end, or at EOF for untagged files.
   dv_tell reports the source frame after the last sample, including any wraps. */
int dv_read_looped(DieselVorbis *v, float *const *channels, int channelCount, int frames);
int dv_seek(DieselVorbis *v, long long frame);
long long dv_tell(DieselVorbis *v);

#ifdef __cplusplus
}
#endif

#endif
