#include "transcribe_abi.h"

_Static_assert(sizeof(transcribe_backend_init_params) == 24, "backend_init_params size");
_Static_assert(sizeof(transcribe_model_load_params) == 32, "model_load_params size");
_Static_assert(sizeof(transcribe_session_params) == 24, "session_params size");
_Static_assert(sizeof(transcribe_run_params) == 104, "run_params size");
_Static_assert(sizeof(transcribe_vad_session_params) == 16, "vad_session_params size");
_Static_assert(sizeof(transcribe_vad_params) == 40, "vad_params size");
_Static_assert(sizeof(transcribe_vad_result) == 32, "vad_result size");
_Static_assert(sizeof(transcribe_vad_segment) == 24, "vad_segment size");
