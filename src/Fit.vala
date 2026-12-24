namespace OculusModels {

public enum Placement {
    NPU,
    GPU,
    GPU_OFFLOAD,
    CPU,
    NONE;

    public string to_string () {
        switch (this) {
            case NPU: return "npu";
            case GPU: return "gpu";
            case GPU_OFFLOAD: return "gpu-offload";
            case CPU: return "cpu";
            default: return "none";
        }
    }
}

public class FitResult : Object {
    public Placement placement { get; set; }
    public string reason { get; set; default = ""; }
    // The first model along the "smaller" chain that fits, when this one does not.
    public string? suggestion { get; set; }
}

public class Fit : Object {
    // Mirrors the Myna policy: NPU first, then the GPU, on battery too: measured on a laptop with an RTX 4070, Qwen3 8B costs about
    // 1.3 J a token on the GPU and 6.8 J on the processor (which draws more power and is four times slower).
    // OCULUS_MODELS_GPU_ON_BATTERY=0 keeps the GPU off on battery.
    public static FitResult check (ModelInfo m, Hardware hw, Catalog catalog, bool gpu_on_battery = true) {
        var r = place (m, hw, gpu_on_battery);
        if (r.placement == Placement.NONE) {
            var next = m.smaller;
            var seen = new GenericSet<string> (str_hash, str_equal);
            while (next != null && !seen.contains (next)) {
                seen.add (next);
                var cand = catalog.find (next);
                if (cand == null) break;
                if (place (cand, hw, gpu_on_battery).placement != Placement.NONE) {
                    r.suggestion = cand.id;
                    break;
                }
                next = cand.smaller;
            }
        }
        return r;
    }

    // What to hand llama-server as -ngl. A model placed on the GPU also gets "auto": the card is checked against its total
    // memory, but the desktop and other programs already hold some, and "999" then fails with an out-of-memory error.
    // "auto" lets llama.cpp fit the layers to what is free.
    public static string gpu_layers (Placement p, bool vram_enough) {
        switch (p) {
            case Placement.GPU:
            case Placement.GPU_OFFLOAD: return "auto";
            case Placement.NPU: return vram_enough ? "auto" : "0";
            default: return "0";
        }
    }

    static FitResult place (ModelInfo m, Hardware hw, bool gpu_on_battery) {
        var r = new FitResult ();

        if (m.supports ("npu") && hw.npu && hw.ram_bytes >= m.ram_bytes) {
            r.placement = Placement.NPU;
            return r;
        }

        bool gpu_allowed = hw.power == PowerSource.AC || (gpu_on_battery && Environment.get_variable ("OCULUS_MODELS_GPU_ON_BATTERY") != "0");
        var vram = hw.best_vram ();
        if (m.supports ("gpu") && vram > 0) {
            if (!gpu_allowed) {
                r.reason = "on battery; the GPU is not used";
            } else if (vram >= m.vram_bytes) {
                r.placement = Placement.GPU;
                return r;
            } else if (m.offload && vram >= m.min_offload_vram_bytes && hw.ram_bytes >= m.ram_bytes) {
                r.placement = Placement.GPU_OFFLOAD;
                r.reason = "needs part of the model in system memory; slower";
                return r;
            }
        }

        if (m.supports ("cpu") && hw.ram_bytes >= m.ram_bytes) {
            r.placement = Placement.CPU;
            if (r.reason == "") r.reason = "runs on the processor; slow";
            return r;
        }

        r.placement = Placement.NONE;
        if (r.reason == "" && m.supports ("npu") && !m.supports ("gpu") && !m.supports ("cpu")) {
            r.reason = "needs an AI accelerator (NPU), which this PC does not have";
        }
        if (r.reason == "") r.reason = "not enough memory";
        return r;
    }

    public static Json.Node result_json (ModelInfo m, FitResult r) {
        var b = new Json.Builder ();
        b.begin_object ();
        b.set_member_name ("placement").add_string_value (r.placement.to_string ());
        b.set_member_name ("reason").add_string_value (r.reason);
        if (r.suggestion != null) b.set_member_name ("suggestion").add_string_value (r.suggestion);
        b.end_object ();
        return b.get_root ();
    }
}

}
