namespace OculusModels {

const double GIB = 1024.0 * 1024.0 * 1024.0;

public class ModelInfo : Object {
    public string id { get; set; }
    public string name { get; set; }
    public string kind { get; set; }
    public uint64 download_bytes { get; set; }
    public uint64 vram_bytes { get; set; }
    public uint64 ram_bytes { get; set; }
    public uint64 min_offload_vram_bytes { get; set; }
    public bool offload { get; set; }
    public string[] devices { get; set; default = {}; }
    public string licence { get; set; }
    public string redistributable { get; set; }
    public bool verified { get; set; }
    // A small model: quick, but easily misled by text it reads and often wrong. Clients say so next to its answers.
    public bool small { get; set; default = false; }
    // Whether the model can call tools (Marble's tool layer, ADR 0041). Chat and coding models on llama.cpp can; the NPU helper
    // answers in text only. The catalog may say otherwise with "tools".
    public bool tools { get; set; default = false; }
    public string? smaller { get; set; }
    // The stable-diffusion.cpp recipe for image and video models (its id for the model family)
    public string? recipe { get; set; }
    // The fill-in-the-middle tokens of a completion model, "" for other models
    public string fim_prefix { get; set; default = ""; }
    public string fim_suffix { get; set; default = ""; }
    public string fim_middle { get; set; default = ""; }

    public bool supports (string device) {
        foreach (var d in devices) {
            if (d == device) return true;
        }
        return false;
    }
}

public class Catalog : Object {
    public GenericArray<ModelInfo> models = new GenericArray<ModelInfo> ();

    public ModelInfo? find (string id) {
        foreach (var m in models) {
            if (m.id == id) return m;
        }
        return null;
    }

    public static Catalog load (string path) throws Error {
        var parser = new Json.Parser ();
        parser.load_from_file (path);
        var root = parser.get_root ().get_object ();
        var catalog = new Catalog ();
        foreach (var node in root.get_array_member ("models").get_elements ()) {
            var o = node.get_object ();
            var m = new ModelInfo ();
            m.id = o.get_string_member ("id");
            m.name = o.get_string_member ("name");
            m.kind = o.get_string_member ("kind");
            m.download_bytes = gib (o, "download_gib");
            m.vram_bytes = gib (o, "vram_gib");
            m.ram_bytes = gib (o, "ram_gib");
            m.min_offload_vram_bytes = o.has_member ("min_offload_vram_gib") ? gib (o, "min_offload_vram_gib") : m.vram_bytes / 2;
            m.offload = o.get_boolean_member ("offload");
            string[] devices = {};
            foreach (var d in o.get_array_member ("devices").get_elements ()) {
                devices += d.get_string ();
            }
            m.devices = devices;
            m.licence = o.get_string_member ("licence");
            m.redistributable = o.get_string_member ("redistributable");
            m.verified = o.get_boolean_member ("verified");
            m.small = o.has_member ("small") && o.get_boolean_member ("small");
            m.tools = o.has_member ("tools") ? o.get_boolean_member ("tools")
                : (m.kind == "chat" || m.kind == "coding") && !(m.devices.length == 1 && m.devices[0] == "npu");
            m.smaller = o.has_member ("smaller") ? o.get_string_member ("smaller") : null;
            m.recipe = o.has_member ("recipe") ? o.get_string_member ("recipe") : m.id;
            if (o.has_member ("fim")) {
                var fim = o.get_object_member ("fim");
                m.fim_prefix = fim.get_string_member ("prefix");
                m.fim_suffix = fim.get_string_member ("suffix");
                m.fim_middle = fim.get_string_member ("middle");
            }
            catalog.models.add (m);
        }
        return catalog;
    }

    static uint64 gib (Json.Object o, string member) {
        return (uint64) (o.get_double_member (member) * GIB);
    }
}

}
