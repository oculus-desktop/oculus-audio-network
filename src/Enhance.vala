/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

/* com.oculusdesktop.AudioEnhance1: an equalizer and night mode for each output, a cleaned-up microphone, several
 * outputs played as one, and rules that switch the output by themselves. Members are only ever added. */
[DBus (name = "com.oculusdesktop.AudioEnhance1")]
public class AudioNetwork.Enhance : Object {
    private const string PATH = "/com/oculusdesktop/AudioEnhance1";
    private const string COMBINED = "oculus-combined";

    private class Chain {
        public string key;
        public string conf;
        public Subprocess? process;
        public string target;
        public string virtual_name;
        /* The default output before we made ours the default, to give back */
        public string previous_default = "";
        public bool stopping = false;
    }

    public uint api_version { get { return 1; } }
    /* JSON: what this computer can do: {"compressor": bool, "echo_cancel": bool} */
    public string capabilities { owned get { return capabilities_json (); } }
    public string output_effects { owned get { return settings.get_string ("output-effects"); } }
    public string mic_cleanup { owned get { return settings.get_string ("mic-cleanup"); } }
    public string[] combined_outputs { owned get { return settings.get_strv ("combined-outputs"); } }
    public string output_rules { owned get { return settings.get_string ("output-rules"); } }

    private DBusConnection bus;
    private DBusConnection? system = null;
    private Settings settings;
    private Link? link;
    private HashTable<string, Chain> chains = new HashTable<string, Chain> (str_hash, str_equal);
    private uint32 combined_module = uint32.MAX;
    private string combined_args = "";
    private bool[] rule_state = {};
    private HashTable<string, string> rule_previous = new HashTable<string, string> (str_hash, str_equal);
    private string network = "";
    private string runtime_dir;
    private bool rules_busy = false;

    public Enhance (DBusConnection bus) {
        this.bus = bus;
        settings = new Settings ("com.oculusdesktop.audioenhance");
        runtime_dir = Path.build_filename (Environment.get_user_runtime_dir (), "oculus-audio");
        DirUtils.create_with_parents (runtime_dir, 0700);
    }

    [DBus (visible = false)]
    public async void start () {
        try {
            link = new Link ();
            if (!yield link.open (null)) {
                warning ("The sound system is not running yet");
                return;
            }

            follow (link);
        } catch (Error e) {
            warning ("Starting: %s", e.message);
        }

        watch_network ();
        yield apply_all ();
        yield check_rules ();
    }

    [DBus (visible = false)]
    public void stop () {
        foreach (var chain in chains.get_values ()) {
            chain.stopping = true;
            if (chain.process != null) {
                chain.process.force_exit ();
            }
        }
    }

    private string capabilities_json () {
        var object = new Json.Object ();
        var libdir = Environment.get_variable ("LADSPA_PATH") ?? "/usr/lib64/ladspa";
        object.set_boolean_member ("compressor",
            FileUtils.test (Path.build_filename (libdir, Chains.COMPRESSOR_PLUGIN + ".so"), FileTest.EXISTS)
            || FileUtils.test ("/usr/lib/ladspa/%s.so".printf (Chains.COMPRESSOR_PLUGIN), FileTest.EXISTS));
        object.set_boolean_member ("echo_cancel", FileUtils.test ("/usr/lib64/spa-0.2/aec/libspa-aec-webrtc.so", FileTest.EXISTS)
            || FileUtils.test ("/usr/lib/spa-0.2/aec/libspa-aec-webrtc.so", FileTest.EXISTS));
        return Json.to_string (wrap (object), false);
    }

    private static Json.Node wrap (Json.Object object) {
        var node = new Json.Node (Json.NodeType.OBJECT);
        node.set_object (object);
        return node;
    }

    /* JSON: the outputs, [{"name","description","port"}] */
    public async string list_outputs () throws Error {
        yield ensure_link ();
        var list = new Json.Array ();
        foreach (var sink in yield link.list_sinks ()) {
            if (sink.name.has_prefix ("oculus-eq.") || sink.name == COMBINED) {
                continue;
            }

            var entry = new Json.Object ();
            entry.set_string_member ("name", sink.name);
            entry.set_string_member ("description", sink.description);
            entry.set_string_member ("port", sink.port);
            list.add_object_element (entry);
        }

        var node = new Json.Node (Json.NodeType.ARRAY);
        node.set_array (list);
        return Json.to_string (node, false);
    }

    /* JSON: the microphones and other inputs, [{"name","description"}] */
    public async string list_inputs () throws Error {
        yield ensure_link ();
        var list = new Json.Array ();
        foreach (var device in yield link.list_devices ()) {
            if (device.kind != "source" || device.monitor || device.name.has_prefix ("oculus-mic.")
                || device.name.has_prefix ("oculus-net.")) {
                continue;
            }

            var entry = new Json.Object ();
            entry.set_string_member ("name", device.name);
            entry.set_string_member ("description", device.description);
            list.add_object_element (entry);
        }

        var node = new Json.Node (Json.NodeType.ARRAY);
        node.set_array (list);
        return Json.to_string (node, false);
    }

    private async void ensure_link () throws Error {
        if (link == null || !link.ready) {
            var fresh = new Link ();
            if (!yield fresh.open (null)) {
                fresh.close ();
                throw new IOError.NOT_CONNECTED ("The sound system is not running");
            }

            follow (fresh);
            link = fresh;
        }
    }

    private void follow (Link followed) {
        followed.sinks_changed.connect (() => check_rules.begin ());
        followed.lost.connect (() => restore.begin ());
        followed.watch_outputs ();
    }

    /* Everything loaded into the sound system went with it: set it up again once it is back */
    private async void restore () {
        combined_module = uint32.MAX;
        combined_args = "";
        rule_state = {};
        while (link == null || !link.ready) {
            yield sleep (1000);
            try {
                yield ensure_link ();
            } catch (Error e) {
                debug ("Waiting for the sound system: %s", e.message);
            }
        }

        yield apply_all ();
        yield check_rules ();
    }

    /* @effects: JSON {"preset": "flat"|"bass"|"voice"|"treble"|"custom", "gains": [10 numbers], "night": bool,
     * "strength": 0 to 100}; "{}" or flat with night off removes it. */
    public async void set_output_effects (string sink, string effects) throws Error {
        if (!Chains.is_safe_name (sink)) {
            throw new DBusError.INVALID_ARGS ("Not an output");
        }

        var update = json_object (effects);
        if (update == null) {
            throw new DBusError.INVALID_ARGS ("Not a JSON object");
        }

        var all = json_object (settings.get_string ("output-effects")) ?? new Json.Object ();
        var entry = normalize_effects (update);
        if (entry == null) {
            all.remove_member (sink);
        } else {
            all.set_object_member (sink, entry);
        }

        settings.set_string ("output-effects", Json.to_string (wrap (all), false));
        yield apply_all ();
        announce ();
    }

    /* Null when there is nothing to apply */
    private Json.Object? normalize_effects (Json.Object update) {
        var preset = update.get_string_member_with_default ("preset", "flat");
        double[] gains;
        if (preset == "custom" && update.has_member ("gains") && update.get_member ("gains").get_node_type () == Json.NodeType.ARRAY) {
            var list = update.get_array_member ("gains");
            gains = new double[list.get_length ()];
            for (uint i = 0; i < gains.length; i++) {
                gains[i] = list.get_double_element (i);
            }

            gains = Chains.clean_gains (gains);
        } else if (preset in Chains.EQ_PRESETS) {
            gains = Chains.preset_gains (preset);
        } else {
            gains = Chains.preset_gains ("flat");
            preset = "flat";
        }

        var night = update.get_boolean_member_with_default ("night", false);
        if (Chains.is_flat (gains) && !night) {
            return null;
        }

        var entry = new Json.Object ();
        entry.set_string_member ("preset", preset);
        var list = new Json.Array ();
        foreach (var gain in gains) {
            list.add_double_element (gain);
        }

        entry.set_array_member ("gains", list);
        entry.set_boolean_member ("night", night);
        entry.set_int_member ("strength", update.get_int_member_with_default ("strength", 50).clamp (0, 100));
        return entry;
    }

    /* The input to clean up, or "" to stop */
    public async void set_mic_cleanup (string source) throws Error {
        if (source != "" && !Chains.is_safe_name (source)) {
            throw new DBusError.INVALID_ARGS ("Not an input");
        }

        settings.set_string ("mic-cleanup", source);
        yield apply_all ();
        announce ();
    }

    /* Outputs to play together as one, two or more; an empty list ends it */
    public async void set_combined_outputs (string[] sinks) throws Error {
        foreach (var sink in sinks) {
            if (!Chains.is_safe_name (sink)) {
                throw new DBusError.INVALID_ARGS ("Not an output");
            }
        }

        settings.set_strv ("combined-outputs", sinks.length >= 2 ? sinks : new string[0]);
        yield apply_all ();
        announce ();
    }

    public async void set_output_rules (string rules) throws Error {
        Json.Node? root = null;
        try {
            root = rules.length < 64 * 1024 ? Json.from_string (rules) : null;
        } catch (Error e) {
            root = null;
        }

        if (root == null || root.get_node_type () != Json.NodeType.ARRAY) {
            throw new DBusError.INVALID_ARGS ("Not a JSON list");
        }

        settings.set_string ("output-rules", rules);
        rule_state = {};
        yield check_rules ();
        announce ();
    }

    private static Json.Object? json_object (string text) {
        try {
            var node = text.length < 256 * 1024 ? Json.from_string (text) : null;
            return node != null && node.get_node_type () == Json.NodeType.OBJECT ? node.get_object () : null;
        } catch (Error e) {
            return null;
        }
    }

    /* Makes what runs match what the user chose */
    private async void apply_all () {
        try {
            yield ensure_link ();
        } catch (Error e) {
            debug ("Applying: %s", e.message);
            return;
        }

        var wanted = new HashTable<string, string> (str_hash, str_equal);
        var effects = json_object (settings.get_string ("output-effects")) ?? new Json.Object ();
        var compressor = json_object (capabilities_json ()).get_boolean_member ("compressor");
        foreach (unowned string sink in effects.get_members ()) {
            if (!Chains.is_safe_name (sink) || effects.get_member (sink).get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }

            var entry = effects.get_object_member (sink);
            var gains = new double[10];
            if (entry.has_member ("gains")) {
                var list = entry.get_array_member ("gains");
                for (uint i = 0; i < list.get_length () && i < 10; i++) {
                    gains[i] = list.get_double_element (i);
                }
            }

            var conf = Chains.output_chain (sink, "oculus-eq." + sink, "Enhanced sound", gains,
                                            entry.get_boolean_member_with_default ("night", false),
                                            (int) entry.get_int_member_with_default ("strength", 50), compressor);
            if (conf != null) {
                wanted["eq:" + sink] = conf;
            }
        }

        var mic = settings.get_string ("mic-cleanup");
        if (mic != "") {
            var conf = Chains.microphone_chain (mic, "oculus-mic." + mic, "Clean microphone");
            if (conf != null) {
                wanted["mic:" + mic] = conf;
            }
        }

        // Stop what is no longer wanted, start what is new, restart what changed
        foreach (var key in chains.get_keys_as_array ()) {
            if (!wanted.contains (key) || chains[key].conf != wanted[key]) {
                yield stop_chain (key);
            }
        }

        foreach (var key in wanted.get_keys ()) {
            if (!chains.contains (key)) {
                yield start_chain (key, wanted[key]);
            }
        }

        yield apply_combined ();
    }

    private async void start_chain (string key, string conf) {
        var chain = new Chain ();
        chain.key = key;
        chain.conf = conf;
        var file = Path.build_filename (runtime_dir, "%s.conf".printf (Checksum.compute_for_string (ChecksumType.SHA1, key)));
        try {
            FileUtils.set_contents (file, conf);
            chain.process = new Subprocess (SubprocessFlags.STDERR_SILENCE | SubprocessFlags.STDOUT_SILENCE,
                                            "pipewire", "-c", file);
        } catch (Error e) {
            warning ("Starting %s: %s", key, e.message);
            return;
        }

        chains[key] = chain;
        if (key.has_prefix ("eq:")) {
            chain.target = key.substring (3);
            chain.virtual_name = "oculus-eq." + chain.target;
            // Wait for the new output to exist, then make it the one apps use
            yield wait_for_sink (chain.virtual_name);
            chain.previous_default = yield link.default_sink ();
            if (chain.previous_default == chain.target || chain.previous_default == "") {
                yield link.set_default_sink (chain.virtual_name);
            } else {
                chain.previous_default = "";
            }
        }

        // If it ends by itself, bring it back
        chain.process.wait_async.begin (null, (obj, res) => {
            try {
                chain.process.wait_async.end (res);
            } catch (Error e) {
                debug ("Waiting: %s", e.message);
            }

            if (!chain.stopping && chains[key] == chain) {
                chains.remove (key);
                Timeout.add_seconds (3, () => {
                    apply_all.begin ();
                    return Source.REMOVE;
                });
            }
        });
    }

    private async void stop_chain (string key) {
        var chain = chains[key];
        if (chain == null) {
            return;
        }

        chain.stopping = true;
        chains.remove (key);
        if (chain.previous_default != "" && link != null) {
            yield link.set_default_sink (chain.previous_default);
        }

        if (chain.process != null) {
            chain.process.force_exit ();
        }

        FileUtils.remove (Path.build_filename (runtime_dir,
                          "%s.conf".printf (Checksum.compute_for_string (ChecksumType.SHA1, key))));
    }

    private async void wait_for_sink (string name) {
        for (int i = 0; i < 25; i++) {
            foreach (var sink in yield link.list_sinks ()) {
                if (sink.name == name) {
                    return;
                }
            }

            yield sleep (200);
        }
    }

    private async void sleep (uint ms) {
        Timeout.add (ms, () => {
            sleep.callback ();
            return Source.REMOVE;
        });
        yield;
    }

    private async void apply_combined () {
        var sinks = settings.get_strv ("combined-outputs");
        var args = Chains.combined_sink (sinks, COMBINED, "All selected outputs") ?? "";
        if (args == combined_args) {
            return;
        }

        if (combined_module != uint32.MAX) {
            yield link.unload_module (combined_module);
            combined_module = uint32.MAX;
        }

        combined_args = "";
        if (args != "") {
            combined_module = yield link.load_module ("module-combine-sink", args);
            if (combined_module != uint32.MAX) {
                combined_args = args;
            } else {
                warning ("The sound system would not combine those outputs");
            }
        }
    }

    /* Follows the network in use, for rules about where the computer is */
    private void watch_network () {
        try {
            system = Bus.get_sync (BusType.SYSTEM);
        } catch (Error e) {
            debug ("No system bus: %s", e.message);
            return;
        }
        system.signal_subscribe ("org.freedesktop.NetworkManager", "org.freedesktop.DBus.Properties", "PropertiesChanged",
                              "/org/freedesktop/NetworkManager", null, DBusSignalFlags.NONE, () => {
            read_network.begin ();
        });
        read_network.begin ();
    }

    private async void read_network () {
        string fresh = "";
        try {
            var reply = yield system.call ("org.freedesktop.NetworkManager", "/org/freedesktop/NetworkManager",
                                        "org.freedesktop.DBus.Properties", "Get",
                                        new Variant ("(ss)", "org.freedesktop.NetworkManager", "PrimaryConnection"),
                                        new VariantType ("(v)"), DBusCallFlags.NO_AUTO_START, -1);
            var path = reply.get_child_value (0).get_variant ().get_string ();
            if (path != "/") {
                var id = yield system.call ("org.freedesktop.NetworkManager", path, "org.freedesktop.DBus.Properties", "Get",
                                         new Variant ("(ss)", "org.freedesktop.NetworkManager.Connection.Active", "Id"),
                                         new VariantType ("(v)"), DBusCallFlags.NO_AUTO_START, -1);
                fresh = id.get_child_value (0).get_variant ().get_string ();
            }
        } catch (Error e) {
            debug ("Reading the network: %s", e.message);
        }

        if (fresh != network) {
            network = fresh;
            yield check_rules ();
        }
    }

    private async void check_rules () {
        if (rules_busy || link == null) {
            return;
        }

        rules_busy = true;
        try {
            var rules = Json.from_string (settings.get_string ("output-rules")).get_array ();
            var sinks = yield link.list_sinks ();
            string[] names = {};
            string[] ports = {};
            foreach (var sink in sinks) {
                names += sink.name;
                ports += sink.port;
            }

            var states = Chains.rule_states (rules, names, ports, network);
            bool first = rule_state.length != states.length;
            for (int i = 0; i < states.length; i++) {
                // Never holds, and has no output to read
                if (rules.get_element (i).get_node_type () != Json.NodeType.OBJECT) {
                    continue;
                }

                var was = !first && rule_state[i];
                var target = rules.get_object_element (i).get_string_member_with_default ("sink", "");
                if (states[i] && !was) {
                    var current = yield link.default_sink ();
                    if (current != target) {
                        rule_previous[i.to_string ()] = current;
                        yield link.set_default_sink (target);
                    }
                } else if (!states[i] && was) {
                    var back = rule_previous[i.to_string ()];
                    var current = yield link.default_sink ();
                    if (back != null && current == target) {
                        yield link.set_default_sink (back);
                    }
                }
            }

            rule_state = states;
        } catch (Error e) {
            debug ("Checking rules: %s", e.message);
        }

        rules_busy = false;
    }

    private void announce () {
        var properties = new VariantBuilder (new VariantType ("a{sv}"));
        properties.add ("{sv}", "OutputEffects", new Variant.string (output_effects));
        properties.add ("{sv}", "MicCleanup", new Variant.string (mic_cleanup));
        properties.add ("{sv}", "CombinedOutputs", new Variant.strv (combined_outputs));
        properties.add ("{sv}", "OutputRules", new Variant.string (output_rules));
        try {
            bus.emit_signal (null, PATH, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                             new Variant ("(sa{sv}as)", "com.oculusdesktop.AudioEnhance1", properties,
                                          (VariantBuilder?) null));
        } catch (Error e) {
            warning ("Announcing: %s", e.message);
        }
    }
}
