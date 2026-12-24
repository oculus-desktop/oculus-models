using OculusModels;

Hardware desktop () {
    var hw = new Hardware ();
    hw.ram_bytes = (uint64) (62 * GIB);
    hw.npu = true;
    var g = new Gpu ();
    g.name = "RTX 5060 Ti"; g.vendor = "nvidia"; g.vram_bytes = 16311UL * 1024 * 1024;
    hw.gpus.add (g);
    return hw;
}

Hardware laptop () {
    var hw = new Hardware ();
    hw.ram_bytes = (uint64) (31 * GIB);
    var g = new Gpu ();
    g.name = "RTX 4070 Laptop"; g.vendor = "nvidia"; g.vram_bytes = 8188UL * 1024 * 1024;
    hw.gpus.add (g);
    return hw;
}

// A PC with a card of the size its box says, which reports a little less, and as much memory less what firmware takes
string best_debugger (int vram_gb, int ram_gb) {
    var hw = new Hardware ();
    hw.ram_bytes = (uint64) ((ram_gb - 2) * GIB);
    if (vram_gb > 0) {
        var g = new Gpu ();
        g.name = "card"; g.vendor = "nvidia"; g.vram_bytes = (vram_gb * 1024UL - 8) * 1024 * 1024;
        hw.gpus.add (g);
    }
    var best = "";
    var rank = -1;
    foreach (var m in c.models) {
        if (m.debug_rank_on (hw) > rank && Fit.check (m, hw, c).placement != Placement.NONE) {
            rank = m.debug_rank_on (hw);
            best = m.id;
        }
    }
    return best;
}

Placement place (Catalog c, string id, Hardware hw, bool gpu_on_battery = false) {
    return Fit.check (c.find (id), hw, c, gpu_on_battery).placement;
}

Catalog c;

int main (string[] args) {
    Test.init (ref args);
    var path = Environment.get_variable ("CATALOG") ?? "../data/catalog.json";
    try {
        c = Catalog.load (path);
    } catch (Error e) {
        error ("Could not load %s: %s", path, e.message);
    }

    Test.add_func ("/fit/desktop", () => {
        var hw = desktop ();
        assert (place (c, "qwen3-4b-npu", hw) == Placement.NPU);
        assert (place (c, "devstral-small-2", hw) == Placement.GPU_OFFLOAD);
        assert (place (c, "z-image-turbo", hw) == Placement.GPU);
        // 16 GiB nominal against a 15.9 GiB card: even the desktop offloads a little for video.
        assert (place (c, "wan-2.2-ti2v-5b", hw) == Placement.GPU_OFFLOAD);
    });

    Test.add_func ("/fit/laptop", () => {
        var hw = laptop ();
        // No NPU on the laptop. The music model needs 3 GiB, so it fits the 8 GiB card; the larger image and video models offload.
        // The NPU model has nowhere else to run
        assert (place (c, "qwen3-4b-npu", hw) == Placement.NONE);
        // and it says why, not "not enough memory"
        assert (Fit.check (c.find ("qwen3-4b-npu"), hw, c).reason.contains ("NPU"));
        assert (place (c, "ace-step-1.5-turbo", hw) == Placement.GPU);
        assert (place (c, "flux2-klein-4b", hw) == Placement.GPU_OFFLOAD);
        assert (place (c, "wan-2.2-ti2v-5b", hw) == Placement.GPU_OFFLOAD);
        assert (place (c, "devstral-small-2", hw) == Placement.GPU_OFFLOAD);
    });

    Test.add_func ("/fit/debugging-tiers", () => {
        // The model Feedback would offer: the highest debug_rank that is given on this PC and can run there
        assert (best_debugger (4, 16) == "");
        assert (best_debugger (8, 16) == "qwen3.5-9b");
        assert (best_debugger (12, 32) == "gemma-4-12b");
        assert (best_debugger (16, 32) == "gemma-4-12b");
        assert (best_debugger (16, 64) == "qwen4-35b-a3b");
        assert (best_debugger (24, 64) == "qwen3.8-27b");
        assert (best_debugger (0, 64) == "");
    });

    Test.add_func ("/fit/layers", () => {
        // A GPU placement never asks for every layer: the desktop holds some of the card's memory
        assert (Fit.gpu_layers (Placement.GPU, true) == "auto");
        assert (Fit.gpu_layers (Placement.GPU_OFFLOAD, false) == "auto");
        assert (Fit.gpu_layers (Placement.CPU, false) == "0");
        assert (Fit.gpu_layers (Placement.NPU, false) == "0");
    });

    Test.add_func ("/fit/battery", () => {
        var hw = laptop ();
        hw.power = PowerSource.BATTERY;
        // With the GPU switched off for battery, models that can run on the CPU do, the rest do not run.
        assert (place (c, "qwen3-8b", hw) == Placement.CPU);
        assert (place (c, "ace-step-1.5-turbo", hw) == Placement.CPU);
        assert (place (c, "flux2-klein-4b", hw) == Placement.NONE);
        assert (place (c, "flux2-klein-4b", hw, true) == Placement.GPU_OFFLOAD);
        // The default is to use the GPU on battery
        assert (Fit.check (c.find ("qwen3-8b"), hw, c).placement == Placement.GPU);
    });

    Test.add_func ("/fit/suggestion", () => {
        var hw = new Hardware ();
        hw.ram_bytes = (uint64) (8 * GIB);
        var r = Fit.check (c.find ("devstral-small-2"), hw, c);
        assert (r.placement == Placement.NONE);
        // qwen3-8b needs 8 GiB of RAM on the CPU, which this PC has.
        assert (r.suggestion == "qwen3-8b");
        var none = Fit.check (c.find ("z-image-turbo"), hw, c);
        assert (none.placement == Placement.NONE);
        assert (none.suggestion == null);
    });

    Test.add_func ("/api/routes", () => {
        var api = new Api (desktop (), c, new Store ("/nonexistent"));
        string body;
        assert (api.handle ("GET", "/v1/models", out body) == 200);
        assert (api.handle ("GET", "/oculus/v1/catalog", out body) == 200);
        assert (body.contains ("\"placement\":\"gpu\""));
        // A completion model tells clients its fill-in-the-middle tokens
        assert (body.contains ("\"fim\":{\"prefix\":\"<|fim_prefix|>\",\"suffix\":\"<|fim_suffix|>\",\"middle\":\"<|fim_middle|>\"}"));
        // The 4B model for the NPU is marked small; the others say so too, as false
        assert (body.contains ("\"id\":\"qwen3-4b-npu\"") && body.contains ("\"small\":true"));
        assert (body.contains ("\"small\":false"));
        // Tool support: the NPU helper answers in text only, the llama.cpp chat models can call tools
        assert (c.find ("qwen3-4b-npu").tools == false);
        assert (c.find ("qwen3-8b").tools == true);
        assert (body.contains ("\"tools\":true") && body.contains ("\"tools\":false"));
        assert (api.handle ("POST", "/v1/chat/completions", out body) == 501);
        assert (api.handle ("GET", "/nope", out body) == 404);
    });

    Test.add_func ("/api/model-list", () => {
        // Only installed models are listed, each with where it runs and what it can do
        var root = DirUtils.make_tmp ("modellist-XXXXXX");
        foreach (var id in new string[] { "qwen3-8b", "qwen3-4b-npu", "ace-step-1.5-turbo" }) {
            DirUtils.create_with_parents (Path.build_filename (root, id), 0700);
            FileUtils.set_contents (Path.build_filename (root, id, "installed.json"), "{}");
        }
        string body;
        var api = new Api (desktop (), c, new Store (root));
        assert (api.handle ("GET", "/oculus/v1/models", out body) == 200);
        var list = Json.from_string (body).get_object ().get_array_member ("models");
        assert (list.get_length () == 3);
        var by_id = new HashTable<string, Json.Object> (str_hash, str_equal);
        foreach (var n in list.get_elements ()) by_id[n.get_object ().get_string_member ("id")] = n.get_object ();
        var eight = by_id["qwen3-8b"];
        assert (eight.get_string_member ("provider") == "oculus" && eight.get_string_member ("where") == "local");
        assert (eight.get_string_member ("device") == "gpu" && eight.get_boolean_member ("tools") && !eight.get_boolean_member ("small"));
        var four = by_id["qwen3-4b-npu"];
        assert (four.get_string_member ("device") == "npu" && four.get_boolean_member ("small") && !four.get_boolean_member ("tools"));
        assert (!by_id["ace-step-1.5-turbo"].get_boolean_member ("tools"));
        Store.remove_tree (root);
    });

    return Test.run ();
}
