namespace OculusModels {

public enum PowerSource {
    AC,
    BATTERY;

    public string to_string () {
        return this == AC ? "ac" : "battery";
    }
}

public class Gpu : Object {
    public string name { get; set; }
    public string vendor { get; set; }
    public uint64 vram_bytes { get; set; }
}

public class Hardware : Object {
    public uint64 ram_bytes { get; set; }
    public bool npu { get; set; }
    public PowerSource power { get; set; default = PowerSource.AC; }
    public GenericArray<Gpu> gpus = new GenericArray<Gpu> ();

    public uint64 best_vram () {
        uint64 best = 0;
        foreach (var g in gpus) {
            if (g.vram_bytes > best) best = g.vram_bytes;
        }
        return best;
    }

    public static Hardware probe () {
        var hw = new Hardware ();
        hw.ram_bytes = read_ram ();
        hw.npu = has_npu ();
        hw.power = read_power ();
        probe_nvidia (hw);
        probe_amd (hw);
        return hw;
    }

    static uint64 read_ram () {
        try {
            string text;
            FileUtils.get_contents ("/proc/meminfo", out text);
            foreach (var line in text.split ("\n")) {
                if (line.has_prefix ("MemTotal:")) {
                    return uint64.parse (line.split (":")[1].strip ().split (" ")[0]) * 1024;
                }
            }
        } catch (Error e) {
            warning ("Could not read /proc/meminfo: %s", e.message);
        }
        return 0;
    }

    static bool has_npu () {
        try {
            var dir = Dir.open ("/dev/accel");
            return dir.read_name () != null;
        } catch (Error e) {
            return false;
        }
    }

    // Same source as Myna's policy: sysfs, not D-Bus. OCULUS_MODELS_POWER=ac|battery forces it.
    static PowerSource read_power () {
        var forced = Environment.get_variable ("OCULUS_MODELS_POWER");
        if (forced == "battery") return PowerSource.BATTERY;
        if (forced == "ac") return PowerSource.AC;

        bool battery = false;
        try {
            var dir = Dir.open ("/sys/class/power_supply");
            string? name;
            while ((name = dir.read_name ()) != null) {
                var base_path = "/sys/class/power_supply/" + name;
                string type = "";
                string online = "";
                try { FileUtils.get_contents (base_path + "/type", out type); } catch (Error e) {}
                try { FileUtils.get_contents (base_path + "/online", out online); } catch (Error e) {}
                type = type.strip ();
                if (type == "Mains" && online.strip () == "1") return PowerSource.AC;
                if (type == "Battery") battery = true;
            }
        } catch (Error e) {}
        return battery ? PowerSource.BATTERY : PowerSource.AC;
    }

    static void probe_nvidia (Hardware hw) {
        try {
            string output;
            int status;
            Process.spawn_sync (null,
                { "nvidia-smi", "--query-gpu=name,memory.total", "--format=csv,noheader,nounits" },
                null, SpawnFlags.SEARCH_PATH | SpawnFlags.STDERR_TO_DEV_NULL, null, out output, null, out status);
            if (status != 0) return;
            foreach (var line in output.split ("\n")) {
                var parts = line.split (",");
                if (parts.length < 2) continue;
                var g = new Gpu ();
                g.name = parts[0].strip ();
                g.vendor = "nvidia";
                g.vram_bytes = uint64.parse (parts[1].strip ()) * 1024 * 1024;
                hw.gpus.add (g);
            }
        } catch (Error e) {
            // No NVIDIA driver; not an error.
        }
    }

    static void probe_amd (Hardware hw) {
        try {
            var dir = Dir.open ("/sys/class/drm");
            string? name;
            while ((name = dir.read_name ()) != null) {
                if (!/^card\d+$/.match (name)) continue;
                var dev = "/sys/class/drm/" + name + "/device";
                string vram;
                try { FileUtils.get_contents (dev + "/mem_info_vram_total", out vram); } catch (Error e) { continue; }
                var g = new Gpu ();
                g.name = name;
                g.vendor = "amd";
                g.vram_bytes = uint64.parse (vram.strip ());
                hw.gpus.add (g);
            }
        } catch (Error e) {}
    }

    public Json.Node to_json () {
        var b = new Json.Builder ();
        b.begin_object ();
        b.set_member_name ("ram_bytes").add_int_value ((int64) ram_bytes);
        b.set_member_name ("npu").add_boolean_value (npu);
        b.set_member_name ("power").add_string_value (power.to_string ());
        b.set_member_name ("gpus").begin_array ();
        foreach (var g in gpus) {
            b.begin_object ();
            b.set_member_name ("name").add_string_value (g.name);
            b.set_member_name ("vendor").add_string_value (g.vendor);
            b.set_member_name ("vram_bytes").add_int_value ((int64) g.vram_bytes);
            b.end_object ();
        }
        b.end_array ();
        b.end_object ();
        return b.get_root ();
    }
}

}
