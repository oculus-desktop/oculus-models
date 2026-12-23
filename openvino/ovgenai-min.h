/* The part of OpenVINO GenAI's C API that oculus-models-openvino uses, declared here so that building it needs only the
 * runtime library (libopenvino_genai_c), not a -devel package. These match openvino/genai/c/*.h of OpenVINO GenAI 2026.x. */
#pragma once
#include <stddef.h>
#include <stdbool.h>

typedef int ov_status_e;
typedef int ov_genai_chat_history_status_e;
typedef int ov_genai_json_container_status_e;

typedef struct ov_genai_llm_pipeline_opaque ov_genai_llm_pipeline;
typedef struct ov_genai_generation_config_opaque ov_genai_generation_config;
typedef struct ov_genai_decoded_results_opaque ov_genai_decoded_results;
typedef struct ov_genai_perf_metrics_opaque ov_genai_perf_metrics;
typedef struct ov_genai_chat_history_opaque ov_genai_chat_history;
typedef struct ov_genai_json_container_opaque ov_genai_json_container;

typedef enum {
    OV_GENAI_STREAMING_STATUS_RUNNING = 0,
    OV_GENAI_STREAMING_STATUS_STOP = 1,
    OV_GENAI_STREAMING_STATUS_CANCEL = 2
} ov_genai_streaming_status_e;

typedef ov_genai_streaming_status_e (*OvStreamCb)(const char* str, void* args);

typedef struct {
    OvStreamCb callback_func;
    void* args;
} streamer_callback;

ov_status_e ov_genai_llm_pipeline_create(const char* models_path, const char* device, const size_t property_args_size,
                                         ov_genai_llm_pipeline** pipe, ...);
void ov_genai_llm_pipeline_free(ov_genai_llm_pipeline* pipe);
ov_status_e ov_genai_llm_pipeline_generate_with_history(ov_genai_llm_pipeline* pipe, const ov_genai_chat_history* history,
                                                        const ov_genai_generation_config* config,
                                                        const streamer_callback* streamer,
                                                        ov_genai_decoded_results** results);
void ov_genai_decoded_results_free(ov_genai_decoded_results* results);
ov_status_e ov_genai_decoded_results_get_string(const ov_genai_decoded_results* results, char* output, size_t* output_size);
ov_status_e ov_genai_decoded_results_get_perf_metrics(const ov_genai_decoded_results* results, ov_genai_perf_metrics** metrics);
void ov_genai_decoded_results_perf_metrics_free(ov_genai_perf_metrics* metrics);
ov_status_e ov_genai_perf_metrics_get_num_generation_tokens(const ov_genai_perf_metrics* metrics, size_t* n);
ov_status_e ov_genai_perf_metrics_get_num_input_tokens(const ov_genai_perf_metrics* metrics, size_t* n);

ov_status_e ov_genai_generation_config_create(ov_genai_generation_config** config);
void ov_genai_generation_config_free(ov_genai_generation_config* config);
ov_status_e ov_genai_generation_config_set_max_new_tokens(ov_genai_generation_config* config, const size_t value);
ov_status_e ov_genai_generation_config_set_do_sample(ov_genai_generation_config* config, const bool value);
ov_status_e ov_genai_generation_config_set_temperature(ov_genai_generation_config* config, const float value);
ov_status_e ov_genai_generation_config_set_top_p(ov_genai_generation_config* config, const float value);
ov_status_e ov_genai_generation_config_set_stop_strings(ov_genai_generation_config* config, const char** strings,
                                                        const size_t count);
ov_status_e ov_genai_generation_config_set_include_stop_str_in_output(ov_genai_generation_config* config, const bool value);

ov_genai_json_container_status_e ov_genai_json_container_create_from_json_string(ov_genai_json_container** container,
                                                                                 const char* json_str);
void ov_genai_json_container_free(ov_genai_json_container* container);
ov_genai_chat_history_status_e ov_genai_chat_history_create_from_json_container(ov_genai_chat_history** history,
                                                                                const ov_genai_json_container* messages);
void ov_genai_chat_history_free(ov_genai_chat_history* history);
ov_genai_chat_history_status_e ov_genai_chat_history_set_extra_context(ov_genai_chat_history* history,
                                                                       const ov_genai_json_container* extra_context);
