namespace OculusModels {

// Provider API keys, kept in the person's login keyring (oo7 answers the Secret Service on the session bus; libsecret talks
// to it). Only this service reads them: they never go into a file, a log line, an error message, a D-Bus property or a
// signal. Nothing here prints a key, and callers must not either.
public class Secrets : Object {
    static Secret.Schema? schema_cache = null;

    static unowned Secret.Schema schema () {
        if (schema_cache == null) {
            schema_cache = new Secret.Schema ("com.oculusdesktop.Models.ProviderKey", Secret.SchemaFlags.NONE,
                                              "provider", Secret.SchemaAttributeType.STRING);
        }
        return schema_cache;
    }

    static HashTable<string, string> attrs (string provider) {
        var t = new HashTable<string, string> (str_hash, str_equal);
        t["provider"] = provider;
        return t;
    }

    // The key, or null when none is saved or the keyring cannot be reached
    public static async string? lookup (string provider) {
        try {
            return yield Secret.password_lookupv (schema (), attrs (provider), null);
        } catch (Error e) {
            warning ("The keyring did not answer for %s", provider);
            return null;
        }
    }

    public static async bool has (string provider) {
        return (yield lookup (provider)) != null;
    }

    // A key is one printable token; anything else is a paste mistake and is refused before it reaches the keyring
    public static bool plausible (string key) {
        if (key.length < 8 || key.length > 512) return false;
        for (int i = 0; i < key.length; i++) {
            var c = key[i];
            if (c <= ' ' || c == 0x7f) return false;
        }
        return true;
    }

    public static async void save (string provider, string key, string provider_name) throws Error {
        yield Secret.password_storev (schema (), attrs (provider), Secret.COLLECTION_DEFAULT,
                                      "%s API key (Oculus models)".printf (provider_name), key, null);
    }

    public static async void remove (string provider) throws Error {
        yield Secret.password_clearv (schema (), attrs (provider), null);
    }
}

}
