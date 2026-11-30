#ifndef RECORDER_APM_H
#define RECORDER_APM_H

// A small C face for WebRTC's audio processing (echo cancellation AEC3 + noise suppression),
// so Swift can use it without touching C++. Built from Vendor/webrtc (Scripts/build-webrtc.sh).
//
// The processor works in 10 ms frames of mono float samples in [-1, 1]. For each frame, first
// hand it what the speakers played (`render`), then the microphone of the same moment
// (`capture`); it finds the echo delay by itself. Not thread-safe: one thread per instance.

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RecorderAPM RecorderAPM;

/// Noise suppression strength.
typedef enum {
    RecorderAPMNoiseOff = 0,
    RecorderAPMNoiseLow = 1,
    RecorderAPMNoiseModerate = 2,
    RecorderAPMNoiseHigh = 3,
    RecorderAPMNoiseVeryHigh = 4,
} RecorderAPMNoise;

/// Automatic level of the cleaned mic (WebRTC AGC2, adaptive digital gain + limiter, after echo
/// cancellation and noise suppression). Only the gain the processor applies; the mic's own input
/// volume is never touched.
typedef struct {
    int enabled;
    float headroom_db;                    ///< how far below full scale the speech peaks are kept
    float max_gain_db;
    float initial_gain_db;
    float max_gain_change_db_per_second;
    float max_output_noise_level_dbfs;    ///< the gain never lifts the noise above this
} RecorderAPMLevel;

/// `sample_rate`: 16000, 32000 or 48000. `level` may be NULL (no automatic level). Returns NULL
/// if the processor cannot be created.
RecorderAPM *recorder_apm_create(int sample_rate, int echo_cancellation, RecorderAPMNoise noise,
                                 const RecorderAPMLevel *level);
void recorder_apm_destroy(RecorderAPM *apm);

/// Samples in one frame (sample_rate / 100).
int recorder_apm_frame_size(const RecorderAPM *apm);

/// One frame of what the speakers played. Returns 0 on success.
int recorder_apm_render(RecorderAPM *apm, const float *frame);

/// One frame of the microphone; the cleaned frame goes to `out` (may be `in`). Returns 0 on
/// success. The output runs a fixed number of samples behind the input — see CallMixer.
int recorder_apm_capture(RecorderAPM *apm, const float *in, float *out);

/// What the echo canceller currently sees. Each value is -1 while it has none yet.
typedef struct {
    int delay_ms;          ///< estimated echo delay
    double erl_db;         ///< echo return loss: how much quieter the echo is than the original
    double erle_db;        ///< echo return loss enhancement: how much the canceller took out
} RecorderAPMStats;

RecorderAPMStats recorder_apm_stats(RecorderAPM *apm);

#ifdef __cplusplus
}
#endif

#endif
