namespace OculusModels {

// The models an app can offer in its model switcher, as one list. Every entry says where it runs (`where`: "local" now;
// "paired:<computer>" and "cloud:<provider>" when those exist) and who serves it (`provider`), so apps group the list
// by that and need no change when paired computers and cloud providers join. Only installed models are listed.
public class ModelList : Object {
    public Hardware hardware { get; construct; }
    public Catalog catalog { get; construct; }
    public Store store { get; construct; }

    public ModelList (Hardware hardware, Catalog catalog, Store store) {
        Object (hardware: hardware, catalog: catalog, store: store);
    }

    // Whether the model can be given tools. Chat and coding models can, except a model that only runs on the NPU, whose
    // runner does not do tool calls. (To follow the catalog's own `tools` flag once that is merged.)
    public static bool supports_tools (ModelInfo m) {
        if (m.kind != "chat" && m.kind != "coding") return false;
        return !(m.devices.length == 1 && m.devices[0] == "npu");
    }

    public Json.Node to_json () {
        var b = new Json.Builder ();
        b.begin_object ().set_member_name ("models").begin_array ();
        foreach (var m in catalog.models) {
            if (!store.is_installed (m.id)) continue;
            var fit = Fit.check (m, hardware, catalog);
            b.begin_object ();
            b.set_member_name ("id").add_string_value (m.id);
            b.set_member_name ("name").add_string_value (m.name);
            b.set_member_name ("kind").add_string_value (m.kind);
            b.set_member_name ("provider").add_string_value ("oculus");
            b.set_member_name ("where").add_string_value ("local");
            // Where it would run on this computer now: npu, gpu, gpu-offload or cpu ("none" when it no longer fits)
            b.set_member_name ("device").add_string_value (fit.placement.to_string ());
            b.set_member_name ("small").add_boolean_value (m.small);
            b.set_member_name ("tools").add_boolean_value (supports_tools (m));
            b.set_member_name ("fit");
            b.add_value (Fit.result_json (m, fit));
            b.end_object ();
        }
        b.end_array ().end_object ();
        return b.get_root ();
    }
}

}
