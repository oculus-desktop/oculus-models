namespace OculusModels {

errordomain WeightsError {
    BAD_PART
}

// One weights file of an installed model: its name upstream and where it is, relative to the OCI directory
public class WeightsFile : Object {
    public string name = "";
    public string blob = "";
}

// The weights of a model's OCI artifact. The mirror cuts a very large file into pieces, one layer each, so that no layer is
// bigger than the registry takes; such a layer is annotated with its place ("2/3") and the whole file's checksum.
public class Weights : Object {
    const string PART = "org.oculusdesktop.model.part";
    const string WHOLE = "org.oculusdesktop.model.file.sha256";

    static Json.Array layers (string oci) throws Error {
        var parser = new Json.Parser ();
        parser.load_from_file (Path.build_filename (oci, "manifest.json"));
        return parser.get_root ().get_object ().get_array_member ("layers");
    }

    static string annotation (Json.Object layer, string name) {
        if (!layer.has_member ("annotations")) return "";
        return layer.get_object_member ("annotations").get_string_member_with_default (name, "");
    }

    static string hex (string digest) throws Error {
        var h = digest.substring (digest.index_of (":") + 1);
        // The names come from the registry: nothing but a checksum may become a file name
        if (h.length != 64) throw new WeightsError.BAD_PART ("Bad checksum: %s", digest);
        for (int i = 0; i < h.length; i++) {
            if (!h[i].isxdigit ()) throw new WeightsError.BAD_PART ("Bad checksum: %s", digest);
        }
        return h;
    }

    // Every weights file, in the artifact's order, with the pieces of a cut file counted once
    public static WeightsFile[] of (string oci) throws Error {
        WeightsFile[] files = {};
        var seen = new GenericSet<string> (str_hash, str_equal);
        foreach (var node in layers (oci).get_elements ()) {
            var layer = node.get_object ();
            if (!layer.get_string_member ("mediaType").contains ("weights")) continue;
            var whole = annotation (layer, WHOLE);
            var blob = hex (whole != "" ? whole : layer.get_string_member ("digest"));
            if (seen.contains (blob)) continue;
            seen.add (blob);
            var f = new WeightsFile ();
            f.name = annotation (layer, "org.opencontainers.image.title");
            f.blob = blob;
            files += f;
        }
        return files;
    }

    // Joins the pieces of every cut file into one blob and checks it. Each piece is deleted once it is copied, so this needs
    // room for one extra piece, not a second model.
    public static async void join (string oci) throws Error {
        var files = new GenericArray<string> ();
        var pieces = new HashTable<string, GenericArray<string>> (str_hash, str_equal);
        foreach (var node in layers (oci).get_elements ()) {
            var layer = node.get_object ();
            var whole = annotation (layer, WHOLE);
            if (whole == "") continue;
            var name = hex (whole);
            if (pieces.get (name) == null) {
                pieces.set (name, new GenericArray<string> ());
                files.add (name);
            }
            var list = pieces.get (name);
            // The mirror writes the pieces in order; anything else is a broken artifact
            if (!annotation (layer, PART).has_prefix ("%d/".printf ((int) list.length + 1))) {
                throw new WeightsError.BAD_PART ("The pieces of %s are out of order", name);
            }
            list.add (hex (layer.get_string_member ("digest")));
        }
        foreach (var name in files) {
            var out_file = File.new_for_path (Path.build_filename (oci, name));
            var output = yield out_file.replace_async (null, false, FileCreateFlags.PRIVATE);
            var sum = new Checksum (ChecksumType.SHA256);
            var buffer = new uint8[4 * 1024 * 1024];
            var list = pieces.get (name);
            for (uint i = 0; i < list.length; i++) {
                var piece = File.new_for_path (Path.build_filename (oci, list[i]));
                var input = yield piece.read_async ();
                while (true) {
                    var n = yield input.read_async (buffer);
                    if (n <= 0) break;
                    sum.update (buffer, (size_t) n);
                    yield output.write_all_async (buffer[0:n], Priority.DEFAULT, null, null);
                }
                yield input.close_async ();
                yield piece.delete_async ();
            }
            yield output.close_async ();
            if (sum.get_string () != name) throw new WeightsError.BAD_PART ("The joined file does not match its checksum");
        }
    }
}

}
