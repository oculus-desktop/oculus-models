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
        assert_cmpint (place (c, "qwen3-4b-npu", hw), CompareOperator.EQ, Placement.NPU);
        assert_cmpint (place (c, "devstral-small-2", hw), CompareOperator.EQ, Placement.GPU_OFFLOAD);
        assert_cmpint (place (c, "z-image-turbo", hw), CompareOperator.EQ, Placement.GPU);
        // 16 GiB nominal against a 15.9 GiB card: even the desktop offloads a little for video.
        assert_cmpint (place (c, "wan-2.2-ti2v-5b", hw), CompareOperator.EQ, Placement.GPU_OFFLOAD);
    });

    Test.add_func ("/fit/laptop", () => {
        var hw = laptop ();
        // No NPU on the laptop. The music model needs 3 GiB, so it fits the 8 GiB card; the larger image and video models offload.
        // The NPU model has nowhere else to run
        assert_cmpint (place (c, "qwen3-4b-npu", hw), CompareOperator.EQ, Placement.NONE);
        // and it says why, not "not enough memory"
        assert_true (Fit.check (c.find ("qwen3-4b-npu"), hw, c).reason.contains ("NPU"));
        assert_cmpint (place (c, "ace-step-1.5-turbo", hw), CompareOperator.EQ, Placement.GPU);
        assert_cmpint (place (c, "flux2-klein-4b", hw), CompareOperator.EQ, Placement.GPU_OFFLOAD);
        assert_cmpint (place (c, "wan-2.2-ti2v-5b", hw), CompareOperator.EQ, Placement.GPU_OFFLOAD);
        assert_cmpint (place (c, "devstral-small-2", hw), CompareOperator.EQ, Placement.GPU_OFFLOAD);
    });

    Test.add_func ("/fit/debugging-tiers", () => {
        // The model Feedback would offer: the highest debug_rank that is given on this PC and can run there
        assert_cmpstr (best_debugger (4, 16), CompareOperator.EQ, "");
        assert_cmpstr (best_debugger (8, 16), CompareOperator.EQ, "qwen3.5-9b");
        assert_cmpstr (best_debugger (12, 32), CompareOperator.EQ, "gemma-4-12b");
        assert_cmpstr (best_debugger (16, 32), CompareOperator.EQ, "gemma-4-12b");
        assert_cmpstr (best_debugger (16, 64), CompareOperator.EQ, "qwen4-35b-a3b");
        assert_cmpstr (best_debugger (24, 64), CompareOperator.EQ, "qwen3.8-27b");
        assert_cmpstr (best_debugger (0, 64), CompareOperator.EQ, "");
    });

    Test.add_func ("/fit/layers", () => {
        // A GPU placement never asks for every layer: the desktop holds some of the card's memory
        assert_cmpstr (Fit.gpu_layers (Placement.GPU, true), CompareOperator.EQ, "auto");
        assert_cmpstr (Fit.gpu_layers (Placement.GPU_OFFLOAD, false), CompareOperator.EQ, "auto");
        assert_cmpstr (Fit.gpu_layers (Placement.CPU, false), CompareOperator.EQ, "0");
        assert_cmpstr (Fit.gpu_layers (Placement.NPU, false), CompareOperator.EQ, "0");
    });

    Test.add_func ("/fit/battery", () => {
        var hw = laptop ();
        hw.power = PowerSource.BATTERY;
        // With the GPU switched off for battery, models that can run on the CPU do, the rest do not run.
        assert_cmpint (place (c, "qwen3-8b", hw), CompareOperator.EQ, Placement.CPU);
        assert_cmpint (place (c, "ace-step-1.5-turbo", hw), CompareOperator.EQ, Placement.CPU);
        assert_cmpint (place (c, "flux2-klein-4b", hw), CompareOperator.EQ, Placement.NONE);
        assert_cmpint (place (c, "flux2-klein-4b", hw, true), CompareOperator.EQ, Placement.GPU_OFFLOAD);
        // The default is to use the GPU on battery
        assert_cmpint (Fit.check (c.find ("qwen3-8b"), hw, c).placement, CompareOperator.EQ, Placement.GPU);
    });

    Test.add_func ("/fit/suggestion", () => {
        var hw = new Hardware ();
        hw.ram_bytes = (uint64) (8 * GIB);
        var r = Fit.check (c.find ("devstral-small-2"), hw, c);
        assert_cmpint (r.placement, CompareOperator.EQ, Placement.NONE);
        // qwen3-8b needs 8 GiB of RAM on the CPU, which this PC has.
        assert_cmpstr (r.suggestion, CompareOperator.EQ, "qwen3-8b");
        var none = Fit.check (c.find ("z-image-turbo"), hw, c);
        assert_cmpint (none.placement, CompareOperator.EQ, Placement.NONE);
        assert_null (none.suggestion);
    });

    Test.add_func ("/api/routes", () => {
        var api = new Api (desktop (), c, new Store ("/nonexistent"));
        string body;
        assert_cmpuint (api.handle ("GET", "/v1/models", out body), CompareOperator.EQ, 200);
        assert_cmpuint (api.handle ("GET", "/oculus/v1/catalog", out body), CompareOperator.EQ, 200);
        assert_true (body.contains ("\"placement\":\"gpu\""));
        // A completion model tells clients its fill-in-the-middle tokens
        assert_true (body.contains ("\"fim\":{\"prefix\":\"<|fim_prefix|>\",\"suffix\":\"<|fim_suffix|>\",\"middle\":\"<|fim_middle|>\"}"));
        // The 4B model for the NPU is marked small; the others say so too, as false
        assert_true (body.contains ("\"id\":\"qwen3-4b-npu\""));
        assert_true (body.contains ("\"small\":true"));
        assert_true (body.contains ("\"small\":false"));
        // Tool support: the NPU helper answers in text only, the llama.cpp chat models can call tools
        assert_false (c.find ("qwen3-4b-npu").tools);
        assert_true (c.find ("qwen3-8b").tools);
        assert_true (body.contains ("\"tools\":true"));
        assert_true (body.contains ("\"tools\":false"));
        assert_cmpuint (api.handle ("POST", "/v1/chat/completions", out body), CompareOperator.EQ, 501);
        assert_cmpuint (api.handle ("GET", "/nope", out body), CompareOperator.EQ, 404);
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
        assert_cmpuint (api.handle ("GET", "/oculus/v1/models", out body), CompareOperator.EQ, 200);
        var list = Json.from_string (body).get_object ().get_array_member ("models");
        assert_cmpuint (list.get_length (), CompareOperator.EQ, 3);
        var by_id = new HashTable<string, Json.Object> (str_hash, str_equal);
        foreach (var n in list.get_elements ()) by_id[n.get_object ().get_string_member ("id")] = n.get_object ();
        var eight = by_id["qwen3-8b"];
        assert_cmpstr (eight.get_string_member ("provider"), CompareOperator.EQ, "oculus");
        assert_cmpstr (eight.get_string_member ("where"), CompareOperator.EQ, "local");
        assert_cmpstr (eight.get_string_member ("device"), CompareOperator.EQ, "gpu");
        assert_true (eight.get_boolean_member ("tools"));
        assert_false (eight.get_boolean_member ("small"));
        var four = by_id["qwen3-4b-npu"];
        assert_cmpstr (four.get_string_member ("device"), CompareOperator.EQ, "npu");
        assert_true (four.get_boolean_member ("small"));
        assert_false (four.get_boolean_member ("tools"));
        assert_false (by_id["ace-step-1.5-turbo"].get_boolean_member ("tools"));
        Store.remove_tree (root);
    });

    return Test.run ();
}
