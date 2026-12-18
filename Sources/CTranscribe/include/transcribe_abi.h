#ifndef TRANSCRIBE_ABI_H
#define TRANSCRIBE_ABI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef int32_t transcribe_status;

enum {
    TRANSCRIBE_OK = 0,
    TRANSCRIBE_BACKEND_AUTO = 0,
    TRANSCRIBE_BACKEND_CPU = 1,
    TRANSCRIBE_BACKEND_METAL = 2,
    TRANSCRIBE_TASK_TRANSCRIBE = 0,
    TRANSCRIBE_TIMESTAMPS_NONE = 0,
    TRANSCRIBE_PNC_MODE_DEFAULT = 0,
    TRANSCRIBE_ITN_MODE_DEFAULT = 0,
    TRANSCRIBE_DIARIZE_MODE_OFF = 1
};

struct transcribe_model;
struct transcribe_session;
struct transcribe_vad_session;

typedef struct transcribe_vad_session_params {
    uint64_t struct_size;
    int32_t n_threads;
} transcribe_vad_session_params;

typedef struct transcribe_vad_params {
    uint64_t struct_size;
    double threshold;
    double neg_threshold;
    int32_t min_speech_ms;
    int32_t min_silence_ms;
    int32_t speech_pad_ms;
    int32_t max_speech_ms;
} transcribe_vad_params;

typedef struct transcribe_vad_result {
    uint64_t struct_size;
    int32_t n_probs;
    int64_t first_frame;
    int32_t n_segments;
} transcribe_vad_result;

typedef struct transcribe_vad_segment {
    uint64_t struct_size;
    int64_t start_sample;
    int64_t end_sample;
} transcribe_vad_segment;

typedef struct transcribe_backend_init_params {
    uint64_t struct_size;
    const char *artifact_dir;
    uint32_t allowed_backends;
} transcribe_backend_init_params;

typedef struct transcribe_model_load_params {
    uint64_t struct_size;
    int backend;
    void *device;
    bool no_mmap;
} transcribe_model_load_params;

typedef struct transcribe_session_params {
    uint64_t struct_size;
    int n_threads;
    int kv_type;
    int32_t n_ctx;
} transcribe_session_params;

typedef struct transcribe_run_params {
    uint64_t struct_size;
    int task;
    int timestamps;
    int pnc;
    int itn;
    int diarize;
    const char *language;
    const char *target_language;
    bool keep_special_tags;
    void *family;
    int32_t spec_k_drafts;
    void *vocabulary;
    int32_t n_vocabulary;
    const char *prompt;
    const char *prefix;
} transcribe_run_params;

#ifdef __cplusplus
}
#endif

#endif // TRANSCRIBE_ABI_H
