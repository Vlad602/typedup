#include "recorder_apm.h"

#include <utility>
#include <vector>

#include "api/audio/audio_processing.h"
#include "api/scoped_refptr.h"

struct RecorderAPM {
    rtc::scoped_refptr<webrtc::AudioProcessing> apm;
    webrtc::StreamConfig stream;
    int frame;
    std::vector<float> renderScratch;  // ProcessReverseStream wants an output; nothing reads it

    RecorderAPM(rtc::scoped_refptr<webrtc::AudioProcessing> a, int sampleRate)
        : apm(std::move(a)), stream(sampleRate, 1), frame(sampleRate / 100), renderScratch(frame) {}
};

extern "C" RecorderAPM *recorder_apm_create(int sample_rate, int echo_cancellation, RecorderAPMNoise noise,
                                            const RecorderAPMLevel *level) {
    if (sample_rate != 16000 && sample_rate != 32000 && sample_rate != 48000) return nullptr;
    using NS = webrtc::AudioProcessing::Config::NoiseSuppression;
    webrtc::AudioProcessing::Config config;
    config.echo_canceller.enabled = echo_cancellation != 0;
    config.echo_canceller.mobile_mode = false;
    config.high_pass_filter.enabled = true;
    config.noise_suppression.enabled = noise != RecorderAPMNoiseOff;
    switch (noise) {
        case RecorderAPMNoiseLow: config.noise_suppression.level = NS::kLow; break;
        case RecorderAPMNoiseModerate: config.noise_suppression.level = NS::kModerate; break;
        case RecorderAPMNoiseVeryHigh: config.noise_suppression.level = NS::kVeryHigh; break;
        default: config.noise_suppression.level = NS::kHigh; break;
    }
    config.gain_controller1.enabled = false;
    config.gain_controller2.enabled = false;
    if (level && level->enabled) {
        auto &agc = config.gain_controller2;
        agc.enabled = true;
        agc.input_volume_controller.enabled = false;   // never touch the mic's input volume
        agc.adaptive_digital.enabled = true;
        agc.adaptive_digital.headroom_db = level->headroom_db;
        agc.adaptive_digital.max_gain_db = level->max_gain_db;
        agc.adaptive_digital.initial_gain_db = level->initial_gain_db;
        agc.adaptive_digital.max_gain_change_db_per_second = level->max_gain_change_db_per_second;
        agc.adaptive_digital.max_output_noise_level_dbfs = level->max_output_noise_level_dbfs;
        agc.fixed_digital.gain_db = 0;
    }

    rtc::scoped_refptr<webrtc::AudioProcessing> apm = webrtc::AudioProcessingBuilder().Create();
    if (!apm) return nullptr;
    apm->ApplyConfig(config);
    return new RecorderAPM(std::move(apm), sample_rate);
}

extern "C" void recorder_apm_destroy(RecorderAPM *apm) { delete apm; }

extern "C" int recorder_apm_frame_size(const RecorderAPM *apm) { return apm ? apm->frame : 0; }

extern "C" int recorder_apm_render(RecorderAPM *apm, const float *frame) {
    const float *src[1] = {frame};
    float *dst[1] = {apm->renderScratch.data()};
    return apm->apm->ProcessReverseStream(src, apm->stream, apm->stream, dst);
}

extern "C" int recorder_apm_capture(RecorderAPM *apm, const float *in, float *out) {
    const float *src[1] = {in};
    float *dst[1] = {out};
    return apm->apm->ProcessStream(src, apm->stream, apm->stream, dst);
}

extern "C" RecorderAPMStats recorder_apm_stats(RecorderAPM *apm) {
    webrtc::AudioProcessingStats s = apm->apm->GetStatistics();
    RecorderAPMStats out;
    out.delay_ms = s.delay_ms ? *s.delay_ms : -1;
    out.erl_db = s.echo_return_loss ? *s.echo_return_loss : -1;
    out.erle_db = s.echo_return_loss_enhancement ? *s.echo_return_loss_enhancement : -1;
    return out;
}
