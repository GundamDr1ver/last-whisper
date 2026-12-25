// Minimal self-contained CLI wrapper around transcribe.cpp's C ABI (transcribe.h v0.6.0).
// Usage: transcribe-cli -m <model.gguf> -f <16kHz-mono-pcm16.wav>
// Outputs JSON on stdout: {"text": "..."}

#include "transcribe.h"
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint16_t read_u16_le(const uint8_t * p) {
    return (uint16_t) p[0] | ((uint16_t) p[1] << 8);
}

static uint32_t read_u32_le(const uint8_t * p) {
    return (uint32_t) p[0] | ((uint32_t) p[1] << 8) | ((uint32_t) p[2] << 16) | ((uint32_t) p[3] << 24);
}

static int load_wav_16k_mono(const char * path, float ** out_pcm, int * out_samples) {
    FILE * fp = fopen(path, "rb");
    if (!fp) {
        fprintf(stderr, "Failed to open audio file: %s\n", path);
        return -1;
    }
    if (fseek(fp, 0, SEEK_END) != 0) { fclose(fp); return -1; }
    long size = ftell(fp);
    if (size < 44) { fclose(fp); fprintf(stderr, "WAV too small\n"); return -1; }
    rewind(fp);

    uint8_t * buf = (uint8_t *) malloc((size_t) size);
    if (!buf) { fclose(fp); return -1; }
    if (fread(buf, 1, (size_t) size, fp) != (size_t) size) {
        free(buf);
        fclose(fp);
        return -1;
    }
    fclose(fp);

    if (memcmp(buf, "RIFF", 4) != 0 || memcmp(buf + 8, "WAVE", 4) != 0) {
        free(buf);
        fprintf(stderr, "Invalid RIFF/WAVE header\n");
        return -1;
    }

    uint16_t audio_format = 0, channels = 0, bits_per_sample = 0;
    uint32_t sample_rate = 0;
    const uint8_t * data_ptr = NULL;
    uint32_t data_size = 0;

    size_t pos = 12;
    while (pos + 8 <= (size_t) size) {
        const uint8_t * chunk_id = buf + pos;
        uint32_t chunk_size = read_u32_le(buf + pos + 4);
        pos += 8;
        if (pos + chunk_size > (size_t) size) break;
        if (memcmp(chunk_id, "fmt ", 4) == 0 && chunk_size >= 16) {
            audio_format = read_u16_le(buf + pos);
            channels = read_u16_le(buf + pos + 2);
            sample_rate = read_u32_le(buf + pos + 4);
            bits_per_sample = read_u16_le(buf + pos + 14);
        } else if (memcmp(chunk_id, "data", 4) == 0) {
            data_ptr = buf + pos;
            data_size = chunk_size;
            break;
        }
        pos += chunk_size + (chunk_size & 1u);
    }

    if (!data_ptr || channels == 0 || sample_rate == 0) {
        free(buf);
        fprintf(stderr, "Missing fmt/data chunk in WAV\n");
        return -1;
    }
    if ((audio_format != 1 && audio_format != 3) || (bits_per_sample != 16 && bits_per_sample != 32)) {
        free(buf);
        fprintf(stderr, "Unsupported WAV format=%u bits=%u\n", audio_format, bits_per_sample);
        return -1;
    }

    size_t bytes_per_sample = bits_per_sample / 8;
    size_t frame_bytes = bytes_per_sample * channels;
    size_t n_frames = data_size / frame_bytes;
    if (n_frames == 0) {
        free(buf);
        fprintf(stderr, "Empty WAV audio\n");
        return -1;
    }

    float * mono = (float *) malloc(n_frames * sizeof(float));
    if (!mono) { free(buf); return -1; }

    for (size_t i = 0; i < n_frames; ++i) {
        float sum = 0.0f;
        for (uint16_t c = 0; c < channels; ++c) {
            const uint8_t * sp = data_ptr + i * frame_bytes + c * bytes_per_sample;
            float v = 0.0f;
            if (audio_format == 1 && bits_per_sample == 16) {
                int16_t s16 = (int16_t) read_u16_le(sp);
                v = (float) s16 / 32768.0f;
            } else if (audio_format == 3 && bits_per_sample == 32) {
                memcpy(&v, sp, sizeof(float));
            } else if (audio_format == 1 && bits_per_sample == 32) {
                int32_t s32 = (int32_t) read_u32_le(sp);
                v = (float) ((double) s32 / 2147483648.0);
            }
            if (!isfinite(v)) v = 0.0f;
            sum += v;
        }
        mono[i] = sum / (float) channels;
    }
    free(buf);

    if (sample_rate == 16000) {
        *out_pcm = mono;
        *out_samples = (int) n_frames;
        return 0;
    }

    // Linear resample fallback if input WAV is not 16 kHz.
    double ratio = 16000.0 / (double) sample_rate;
    size_t out_n = (size_t) ((double) n_frames * ratio);
    if (out_n == 0) { free(mono); return -1; }
    float * resampled = (float *) malloc(out_n * sizeof(float));
    if (!resampled) { free(mono); return -1; }
    for (size_t i = 0; i < out_n; ++i) {
        double src = (double) i / ratio;
        size_t idx = (size_t) src;
        double frac = src - (double) idx;
        float a = mono[idx < n_frames ? idx : (n_frames - 1)];
        float b = mono[(idx + 1) < n_frames ? (idx + 1) : (n_frames - 1)];
        resampled[i] = (float) (a + (b - a) * frac);
    }
    free(mono);
    *out_pcm = resampled;
    *out_samples = (int) out_n;
    return 0;
}

static void print_json_string(const char * s) {
    putchar('"');
    for (const unsigned char * p = (const unsigned char *) s; *p; ++p) {
        switch (*p) {
            case '"':  fputs("\\\"", stdout); break;
            case '\\': fputs("\\\\", stdout); break;
            case '\b': fputs("\\b", stdout); break;
            case '\f': fputs("\\f", stdout); break;
            case '\n': fputs("\\n", stdout); break;
            case '\r': fputs("\\r", stdout); break;
            case '\t': fputs("\\t", stdout); break;
            default:
                if (*p < 0x20) fprintf(stdout, "\\u%04x", *p);
                else putchar(*p);
        }
    }
    putchar('"');
}

int main(int argc, char ** argv) {
    const char * model_path = NULL;
    const char * wav_path = NULL;
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "-m") == 0 && i + 1 < argc) {
            model_path = argv[++i];
        } else if (strcmp(argv[i], "-f") == 0 && i + 1 < argc) {
            wav_path = argv[++i];
        }
    }
    if (!model_path || !wav_path) {
        fprintf(stderr, "Usage: %s -m <model.gguf> -f <audio.wav>\n", argv[0]);
        return 2;
    }

    transcribe_log_set(NULL, NULL);
    transcribe_init_backends_default();

    float * pcm = NULL;
    int n_samples = 0;
    if (load_wav_16k_mono(wav_path, &pcm, &n_samples) != 0) {
        return 1;
    }

    struct transcribe_model_load_params load_params;
    transcribe_model_load_params_init(&load_params);
    load_params.backend = TRANSCRIBE_BACKEND_AUTO;

    struct transcribe_model * model = NULL;
    transcribe_status st = transcribe_model_load_file(model_path, &load_params, &model);
    if (st != TRANSCRIBE_OK) {
        // say-it rule: fallback to CPU if GPU load fails.
        load_params.backend = TRANSCRIBE_BACKEND_CPU;
        st = transcribe_model_load_file(model_path, &load_params, &model);
    }
    if (st != TRANSCRIBE_OK || !model) {
        fprintf(stderr, "Model load failed: %s\n", transcribe_status_string(st));
        free(pcm);
        return 1;
    }

    struct transcribe_session * session = NULL;
    st = transcribe_session_init(model, NULL, &session);
    if (st != TRANSCRIBE_OK || !session) {
        fprintf(stderr, "Session init failed: %s\n", transcribe_status_string(st));
        transcribe_model_free(model);
        free(pcm);
        return 1;
    }

    st = transcribe_run(session, pcm, n_samples, NULL);
    // say-it rule: keep partial transcript on OUTPUT_TRUNCATED or OUTPUT_REPETITION.
    if (st != TRANSCRIBE_OK &&
        st != TRANSCRIBE_ERR_OUTPUT_TRUNCATED &&
        st != TRANSCRIBE_ERR_OUTPUT_REPETITION) {
        fprintf(stderr, "Transcribe run failed: %s\n", transcribe_status_string(st));
        transcribe_session_free(session);
        transcribe_model_free(model);
        free(pcm);
        return 1;
    }

    const char * text = transcribe_full_text(session);
    fputs("{\"text\":", stdout);
    print_json_string(text ? text : "");
    fputs("}\n", stdout);

    transcribe_session_free(session);
    transcribe_model_free(model);
    free(pcm);
    return 0;
}
