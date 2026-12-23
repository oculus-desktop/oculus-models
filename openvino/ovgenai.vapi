[CCode (cheader_filename = "ovgenai-min.h")]
namespace OvGenai {
    [CCode (cname = "ov_genai_streaming_status_e", cprefix = "OV_GENAI_STREAMING_STATUS_", has_type_id = false)]
    public enum StreamingStatus {
        RUNNING,
        STOP,
        CANCEL
    }

    [CCode (cname = "OvStreamCb", has_target = false)]
    public delegate StreamingStatus StreamCallback (string text, void* args);

    [CCode (cname = "streamer_callback", has_type_id = false)]
    public struct Streamer {
        public StreamCallback callback_func;
        public void* args;
    }

    [CCode (cname = "ov_genai_json_container", free_function = "ov_genai_json_container_free", has_type_id = false)]
    [Compact]
    public class JsonContainer {
        [CCode (cname = "ov_genai_json_container_create_from_json_string")]
        public static int create_from_json_string (out JsonContainer container, string json);
    }

    [CCode (cname = "ov_genai_chat_history", free_function = "ov_genai_chat_history_free", has_type_id = false)]
    [Compact]
    public class ChatHistory {
        [CCode (cname = "ov_genai_chat_history_create_from_json_container")]
        public static int create_from_json_container (out ChatHistory history, JsonContainer messages);
        [CCode (cname = "ov_genai_chat_history_set_extra_context")]
        public int set_extra_context (JsonContainer extra);
    }

    [CCode (cname = "ov_genai_generation_config", free_function = "ov_genai_generation_config_free", has_type_id = false)]
    [Compact]
    public class GenerationConfig {
        [CCode (cname = "ov_genai_generation_config_create")]
        public static int create (out GenerationConfig config);
        [CCode (cname = "ov_genai_generation_config_set_max_new_tokens")]
        public int set_max_new_tokens (size_t value);
        [CCode (cname = "ov_genai_generation_config_set_do_sample")]
        public int set_do_sample (bool value);
        [CCode (cname = "ov_genai_generation_config_set_temperature")]
        public int set_temperature (float value);
        [CCode (cname = "ov_genai_generation_config_set_top_p")]
        public int set_top_p (float value);
        [CCode (cname = "ov_genai_generation_config_set_stop_strings")]
        public int set_stop_strings ([CCode (array_length_pos = 1.1, type = "const char**")] string[] strings);
        [CCode (cname = "ov_genai_generation_config_set_include_stop_str_in_output")]
        public int set_include_stop_str_in_output (bool value);
    }

    [CCode (cname = "ov_genai_perf_metrics", free_function = "ov_genai_decoded_results_perf_metrics_free", has_type_id = false)]
    [Compact]
    public class PerfMetrics {
        [CCode (cname = "ov_genai_perf_metrics_get_num_generation_tokens")]
        public int get_num_generation_tokens (out size_t n);
        [CCode (cname = "ov_genai_perf_metrics_get_num_input_tokens")]
        public int get_num_input_tokens (out size_t n);
    }

    [CCode (cname = "ov_genai_decoded_results", free_function = "ov_genai_decoded_results_free", has_type_id = false)]
    [Compact]
    public class DecodedResults {
        [CCode (cname = "ov_genai_decoded_results_get_string")]
        public int get_string ([CCode (type = "char*", array_length = false)] uint8[]? output, ref size_t size);
        [CCode (cname = "ov_genai_decoded_results_get_perf_metrics")]
        public int get_perf_metrics (out PerfMetrics metrics);
    }

    [CCode (cname = "ov_genai_llm_pipeline", free_function = "ov_genai_llm_pipeline_free", has_type_id = false)]
    [Compact]
    public class LlmPipeline {
        [CCode (cname = "ov_genai_llm_pipeline_create")]
        public static int create (string path, string device, size_t property_args_size, out LlmPipeline pipe, ...);
        [CCode (cname = "ov_genai_llm_pipeline_generate_with_history")]
        public int generate_with_history (ChatHistory history, GenerationConfig config, Streamer? streamer, out DecodedResults results);
    }
}
