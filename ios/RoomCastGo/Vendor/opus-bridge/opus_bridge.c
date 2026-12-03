#include "opus_bridge.h"

#include "opus.h"

OpusEncoder *roomcast_opus_create(int channels, int bitrate, int application, int *error_code) {
    int err = OPUS_OK;
    int ch = channels >= 2 ? 2 : 1;
    int app = application == OPUS_APPLICATION_AUDIO ? OPUS_APPLICATION_AUDIO : OPUS_APPLICATION_VOIP;
    if (bitrate < 6000) {
        bitrate = 6000;
    }
    OpusEncoder *encoder = opus_encoder_create(48000, ch, app, &err);
    if (error_code != 0) {
        *error_code = err;
    }
    if (err != OPUS_OK || encoder == 0) {
        if (encoder != 0) {
            opus_encoder_destroy(encoder);
        }
        return 0;
    }
    opus_encoder_ctl(encoder, OPUS_SET_BITRATE(bitrate));
    opus_encoder_ctl(encoder, OPUS_SET_COMPLEXITY(10));
    /* Constrained VBR stays near the target. Unconstrained VBR dips into a
       watery frame, which is the bubbling sound on a steady 20 ms input. */
    opus_encoder_ctl(encoder, OPUS_SET_VBR(1));
    opus_encoder_ctl(encoder, OPUS_SET_VBR_CONSTRAINT(1));
    opus_encoder_ctl(encoder, OPUS_SET_SIGNAL(app == OPUS_APPLICATION_AUDIO ? OPUS_SIGNAL_MUSIC : OPUS_SIGNAL_VOICE));
    /* Automatic bandwidth switches mid-stream. Each switch is a discontinuity
       both browsers decode as a bubble. Stay full-band. */
    opus_encoder_ctl(encoder, OPUS_SET_MAX_BANDWIDTH(OPUS_BANDWIDTH_FULLBAND));
    opus_encoder_ctl(encoder, OPUS_SET_BANDWIDTH(OPUS_BANDWIDTH_FULLBAND));
    opus_encoder_ctl(encoder, OPUS_SET_DTX(0));
    opus_encoder_ctl(encoder, OPUS_SET_INBAND_FEC(1));
    /* FEC stays on so one lost packet can be repaired. Expecting 15% loss
       spends the frame on redundancy and starves the audible signal. */
    opus_encoder_ctl(encoder, OPUS_SET_PACKET_LOSS_PERC(2));
    opus_encoder_ctl(encoder, OPUS_SET_LSB_DEPTH(24));
    return encoder;
}

int roomcast_opus_encode(
    OpusEncoder *encoder,
    const float *pcm,
    int frame_size,
    unsigned char *out,
    int max_bytes
) {
    if (encoder == 0 || pcm == 0 || out == 0 || frame_size <= 0 || max_bytes <= 0) {
        return OPUS_BAD_ARG;
    }
    return opus_encode_float(encoder, pcm, frame_size, out, max_bytes);
}

void roomcast_opus_destroy(OpusEncoder *encoder) {
    if (encoder != 0) {
        opus_encoder_destroy(encoder);
    }
}
