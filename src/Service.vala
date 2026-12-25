/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

[DBus (name = "com.oculusdesktop.Tailscale1")]
private interface AudioNetwork.TailscaleRemote : Object {
    public abstract string state { owned get; }
    [DBus (name = "SelfIP")]
    public abstract string self_ip { owned get; }
    public abstract string peers { owned get; }
}

/* com.oculusdesktop.AudioNetwork1: share this computer's audio with your other devices on the tailnet, and bring theirs
 * in. Members are only ever added. */
[DBus (name = "com.oculusdesktop.AudioNetwork1")]
public class AudioNetwork.Service : Object {
    private const string PATH = "/com/oculusdesktop/AudioNetwork1";

    private class Tunnel {
        public string id;
        public string peer;
        public string kind;
        public string remote;
        public string latency;
        public string name;
        public uint32 module;
    }

    /* 1: sharing, listing, connecting */
    public uint api_version { get { return 1; } }
    /* The user wants this computer's audio shared */
    public bool sharing { get; private set; default = false; }
    /* Others can reach it now: sharing is on, Tailscale is up and there are devices of the user's own to share with */
    public bool active { get; private set; default = false; }
    /* Why it is not active: "", "off", "no-tailscale" or "no-devices" */
    public string status { get; private set; default = "off"; }
    /* JSON: the connected devices, [{"id","peer","kind","remote","name","latency"}] */
    public string tunnels { owned get { return tunnels_json (); } }

    public signal void changed ();

    private DBusConnection bus;
    private Settings settings;
    private TailscaleRemote? tailscale;
    private Link? own;
    /* What is shared now: the address listened on to the module and arguments */
    private HashTable<string, Proxy> proxies = new HashTable<string, Proxy> (str_hash, str_equal);
    private uint32 airplay_module = uint32.MAX;
    private Subprocess? airplay_receiver;
    private string lan_devices_cache = "[]";
    private HashTable<string, Tunnel> open_tunnels = new HashTable<string, Tunnel> (str_hash, str_equal);
    private bool applying = false;
    private bool apply_again = false;
    private string[] allowed = {};
    private string[] lan_allowed = {};
    private uint announce_source = 0;
    private Cast cast;
    private Mpris mpris;

    public Service (DBusConnection bus) {
        this.bus = bus;
        settings = new Settings ("com.oculusdesktop.audionetwork");
        sharing = settings.get_boolean ("share-enabled");
        cast = new Cast (bus, settings);
        cast.changed.connect (() => announce ());
        mpris = new Mpris (bus);
        cast.use_mpris (mpris);
    }

    /* JSON: the Chromecast devices this computer can play on, [{"id","name","model","ip","manual"}] */
    public string cast_devices { owned get { return cast.devices_json (); } }
    /* JSON: what is being cast now: {"device","name","mode","state","error","tracking","player_state","track"}; "track" is
     * what the device says it is playing: {"title","artist","album","art"} */
    public string cast_state { owned get { return cast.state_json (); } }
    /* Whether each song is shown on the device being cast to */
    public bool cast_show_now_playing { get { return settings.get_boolean ("cast-show-now-playing"); } }

    /* Plays this computer's sound on a device. @what: "audio", or "screen" for a screen or window with its sound. */
    public async void start_cast (string device_id, string what) throws Error {
        yield ensure_own ();
        cast.use_link (own);
        yield cast.start (device_id, what);
    }

    public async void stop_cast () throws Error {
        yield cast.stop ();
    }

    /* For networks that do not announce their devices */
    public void add_cast_device (string name, string ip) throws Error {
        cast.add_manual (name, ip);
    }

    public void remove_cast_device (string id) throws Error {
        cast.remove_manual (id);
    }

    /* Shows each song's title, artist and cover on the device, or only a fixed title */
    public void set_cast_show_now_playing (bool show) throws Error {
        cast.set_show_now_playing (show);
    }

    /* Moves where a song changes on this device by up to two seconds, for players that announce a song early or late */
    public void set_cast_track_timing (string device_id, double seconds) throws Error {
        cast.set_timing (device_id, seconds);
    }

    [DBus (visible = false)]
    public async void start () {
        try {
            tailscale = yield Bus.get_proxy (BusType.SESSION, "com.oculusdesktop.tailscale",
                                             "/com/oculusdesktop/Tailscale1", DBusProxyFlags.NONE);
            ((DBusProxy) tailscale).g_properties_changed.connect (() => apply.begin ());
            ((DBusProxy) tailscale).notify["g-name-owner"].connect (() => apply.begin ());
        } catch (Error e) {
            warning ("Reaching the Tailscale service: %s", e.message);
        }

        cast.start_discovery ();
        mpris.watch.begin ();
        yield apply ();
        yield reconnect_saved ();
    }

    [DBus (name = "SetSharing")]
    public async void enable_sharing (bool enabled) throws Error {
        if (sharing != enabled) {
            sharing = enabled;
            settings.set_boolean ("share-enabled", enabled);
            yield apply ();
        }
    }

    /* JSON: the outputs and inputs the other computer offers, [{"name","description","kind","monitor"}] */
    public async string list_remote (string peer_ip) throws Error {
        var peer = peer_for (peer_ip);
        if (peer == null) {
            throw new DBusError.INVALID_ARGS ("Not one of your devices on the tailnet");
        }

        var link = new Link ();
        if (!yield link.open ("tcp:%s:%u".printf (peer_ip.contains (":") ? "[%s]".printf (peer_ip) : peer_ip, Rules.PORT))) {
            link.close ();
            throw new IOError.HOST_UNREACHABLE ("That device is not sharing its audio with this one");
        }

        var devices = yield link.list_devices ();
        link.close ();

        var list = new Json.Array ();
        foreach (var device in devices) {
            // What came from the other computer is only ever shown; it never reaches a command line unchecked
            var entry = new Json.Object ();
            entry.set_string_member ("name", device.name);
            entry.set_string_member ("description", device.description);
            entry.set_string_member ("kind", device.kind);
            entry.set_boolean_member ("monitor", device.monitor);
            list.add_object_element (entry);
        }

        return to_text_array (list);
    }

    /* Brings a device of @peer_ip in. @kind: "source" or "sink"; @latency: "low", "balanced" or "high". @always:
     * connect again at every login. Returns the tunnel's id. */
    public async string connect_device (string peer_ip, string kind, string remote, string latency, bool always)
            throws Error {
        var name = peer_for (peer_ip);
        if (name == null) {
            throw new DBusError.INVALID_ARGS ("Not one of your devices on the tailnet");
        }

        string local;
        var arguments = Rules.tunnel_module (kind, peer_ip, name, remote, latency, "%s: %s".printf (name, remote),
                                             out local);
        if (arguments == null) {
            throw new DBusError.INVALID_ARGS ("That device cannot be connected");
        }

        if (open_tunnels.contains (local)) {
            return local;
        }

        yield ensure_own ();
        var index = yield own.load_module ("module-tunnel-%s".printf (kind), arguments);
        if (index == uint32.MAX) {
            throw new IOError.FAILED ("The sound system could not connect to that device");
        }

        var tunnel = new Tunnel ();
        tunnel.id = local;
        tunnel.peer = peer_ip;
        tunnel.kind = kind;
        tunnel.remote = remote;
        tunnel.latency = latency;
        tunnel.name = name;
        tunnel.module = index;
        open_tunnels[local] = tunnel;
        if (always) {
            remember (tunnel, true);
        }

        announce ();
        return local;
    }

    public async void disconnect_device (string id) throws Error {
        var tunnel = open_tunnels[id];
        if (tunnel != null) {
            yield ensure_own ();
            yield own.unload_module (tunnel.module);
            open_tunnels.remove (id);
        }

        forget (id);
        announce ();
    }

    /* A device on the local network the user added by hand */
    private class LanDevice {
        public string name;
        public string ip;
    }

    private GenericArray<LanDevice> lan_device_list () {
        var found = new GenericArray<LanDevice> ();
        try {
            foreach (var element in Json.from_string (settings.get_string ("lan-devices")).get_array ().get_elements ()) {
                var entry = element.get_object ();
                var device = new LanDevice ();
                device.ip = entry.get_string_member_with_default ("ip", "");
                device.name = Rules.slug (entry.get_string_member_with_default ("name", device.ip));
                if (Rules.is_ip (device.ip)) {
                    found.add (device);
                }
            }
        } catch (Error e) {
            debug ("Saved devices: %s", e.message);
        }

        return found;
    }

    /* Whether the local network is shared, and on which of this computer's addresses */
    public bool lan_enabled { get { return settings.get_boolean ("lan-enabled"); } }
    public string lan_address { owned get { return settings.get_string ("lan-address"); } }
    /* JSON: [{"name","ip"}], the devices on the local network that may connect */
    public string lan_devices { owned get { return settings.get_string ("lan-devices"); } }
    public bool airplay_send { get { return settings.get_boolean ("airplay-send"); } }
    public bool airplay_receive { get { return settings.get_boolean ("airplay-receive"); } }
    /* The program that lets phones and computers play here is installed */
    public bool airplay_receiver_available { get { return Environment.find_program_in_path ("shairport-sync") != null; } }

    /* Shares with chosen devices on the local network too. Less trusted than your own tailnet: nothing is shared with a
     * device that is not in the list, and the list is only what the user types in. */
    public async void set_lan (bool enabled, string address) throws Error {
        if (enabled && !Rules.is_ip (address)) {
            throw new DBusError.INVALID_ARGS ("Choose an address of this computer");
        }

        settings.set_boolean ("lan-enabled", enabled);
        if (Rules.is_ip (address)) {
            settings.set_string ("lan-address", address);
        }

        yield apply ();
        announce ();
    }

    public async void add_lan_device (string name, string ip) throws Error {
        if (!Rules.is_ip (ip)) {
            throw new DBusError.INVALID_ARGS ("Not an address");
        }

        var list = new Json.Array ();
        foreach (var device in lan_device_list ()) {
            if (device.ip != ip) {
                var entry = new Json.Object ();
                entry.set_string_member ("name", device.name);
                entry.set_string_member ("ip", device.ip);
                list.add_object_element (entry);
            }
        }

        var added = new Json.Object ();
        added.set_string_member ("name", name.strip () == "" ? ip : Rules.slug (name.strip ()));
        added.set_string_member ("ip", ip);
        list.add_object_element (added);
        settings.set_string ("lan-devices", to_text_array (list));
        yield apply ();
        announce ();
    }

    public async void remove_lan_device (string ip) throws Error {
        var list = new Json.Array ();
        foreach (var device in lan_device_list ()) {
            if (device.ip != ip) {
                var entry = new Json.Object ();
                entry.set_string_member ("name", device.name);
                entry.set_string_member ("ip", device.ip);
                list.add_object_element (entry);
            }
        }

        settings.set_string ("lan-devices", to_text_array (list));
        yield apply ();
        announce ();
    }

    /* This computer's addresses on the local network, as JSON ["192.168.1.5"]; not Tailscale's */
    public async string list_addresses () throws Error {
        var list = new Json.Array ();
        try {
            var process = new Subprocess (SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_SILENCE,
                                          "ip", "-4", "-o", "addr", "show", "scope", "global");
            string? output;
            yield process.communicate_utf8_async (null, null, out output, null);
            foreach (unowned string line in (output ?? "").split ("\n")) {
                var words = line.split (" ", -1);
                for (int i = 0; i + 1 < words.length; i++) {
                    if (words[i] == "inet") {
                        var address = words[i + 1].split ("/")[0];
                        if (Rules.is_ip (address) && !address.has_prefix ("100.")) {
                            list.add_string_element (address);
                        }
                    }
                }
            }
        } catch (Error e) {
            debug ("Listing addresses: %s", e.message);
        }

        return to_text_array (list);
    }

    public async void set_airplay (bool send, bool receive) throws Error {
        settings.set_boolean ("airplay-send", send);
        settings.set_boolean ("airplay-receive", receive);
        yield apply ();
        announce ();
    }

    /* Finds AirPlay speakers on the network (they appear as outputs), and lets others play here with shairport-sync */
    private async void apply_airplay () throws Error {
        yield ensure_own ();
        if (settings.get_boolean ("airplay-send") && airplay_module == uint32.MAX) {
            airplay_module = yield own.load_module ("module-raop-discover", "");
            if (airplay_module == uint32.MAX) {
                warning ("The sound system cannot look for AirPlay speakers");
            }
        } else if (!settings.get_boolean ("airplay-send") && airplay_module != uint32.MAX) {
            yield own.unload_module (airplay_module);
            airplay_module = uint32.MAX;
        }

        if (settings.get_boolean ("airplay-receive") && airplay_receiver == null && airplay_receiver_available) {
            try {
                airplay_receiver = new Subprocess (SubprocessFlags.STDERR_SILENCE | SubprocessFlags.STDOUT_SILENCE,
                                                   "shairport-sync", "-a", Rules.slug (Environment.get_host_name ()),
                                                   "-o", "pw");
                var receiver = airplay_receiver;
                receiver.wait_async.begin (null, (obj, res) => {
                    if (airplay_receiver == receiver) {
                        airplay_receiver = null;
                    }
                });
            } catch (Error e) {
                warning ("Starting the AirPlay receiver: %s", e.message);
            }
        } else if (!settings.get_boolean ("airplay-receive") && airplay_receiver != null) {
            airplay_receiver.force_exit ();
            airplay_receiver = null;
        }
    }

    /* JSON: the programs playing sound here, [{"index","name"}] */
    public async string list_apps () throws Error {
        yield ensure_own ();
        var list = new Json.Array ();
        foreach (var app in yield own.list_apps ()) {
            var entry = new Json.Object ();
            entry.set_int_member ("index", app.index);
            entry.set_string_member ("name", app.name);
            list.add_object_element (entry);
        }

        return to_text_array (list);
    }

    /* Plays a program on the output of a device you are connected to ("sink" tunnel), without changing anything else */
    public async void move_app (uint index, string tunnel_id) throws Error {
        var tunnel = open_tunnels[tunnel_id];
        if (tunnel == null || tunnel.kind != "sink") {
            throw new DBusError.INVALID_ARGS ("Not a connected output");
        }

        yield ensure_own ();
        if (!(yield own.move_app (index, tunnel.id))) {
            throw new IOError.FAILED ("That program could not be moved");
        }
    }

    /* Plays a program on this computer's own default output again */
    public async void move_app_back (uint index) throws Error {
        yield ensure_own ();
        var sink = yield own.default_sink ();
        if (sink == "" || !(yield own.move_app (index, sink))) {
            throw new IOError.FAILED ("That program could not be moved");
        }
    }

    private async void ensure_own () throws Error {
        if (own == null || !own.ready) {
            var link = new Link ();
            if (!yield link.open (null)) {
                link.close ();
                throw new IOError.NOT_CONNECTED ("The sound system is not running");
            }

            link.lost.connect (() => restore.begin ());
            own = link;
        }
    }

    /* Everything loaded into the sound system went with it: load it again once it is back */
    private async void restore () {
        open_tunnels.remove_all ();
        airplay_module = uint32.MAX;
        announce ();
        while (own == null || !own.ready) {
            Timeout.add_seconds (1, () => {
                restore.callback ();
                return Source.REMOVE;
            });
            yield;
            try {
                yield ensure_own ();
            } catch (Error e) {
                debug ("Waiting for the sound system: %s", e.message);
            }
        }

        yield apply ();
        yield reconnect_saved ();
    }

    /* The name of the owner's online peer at @ip, or null */
    private string? peer_for (string ip) {
        if (!Rules.is_ip (ip) || !(ip in allowed || ip in lan_allowed)) {
            return null;
        }

        var name = ip;
        foreach (var device in lan_device_list ()) {
            if (device.ip == ip) {
                name = device.name;
            }
        }

        try {
            var root = Json.from_string (tailscale != null ? tailscale.peers : "[]");
            foreach (var element in root.get_array ().get_elements ()) {
                var peer = element.get_object ();
                if (peer.get_string_member_with_default ("ip", "") == ip) {
                    name = peer.get_string_member_with_default ("name", ip);
                }
            }
        } catch (Error e) {
            debug ("Reading peers: %s", e.message);
        }

        return name;
    }

    /* Makes what is shared match the setting, Tailscale and the list of the user's own devices */
    private async void apply () {
        if (applying) {
            apply_again = true;
            return;
        }

        applying = true;
        do {
            apply_again = false;
            string ip = "";
            string peers = "[]";
            bool running = false;
            try {
                if (tailscale != null && ((DBusProxy) tailscale).get_name_owner () != null) {
                    running = tailscale.state == "Running";
                    ip = tailscale.self_ip;
                    peers = tailscale.peers;
                }
            } catch (Error e) {
                debug ("Asking Tailscale: %s", e.message);
            }

            allowed = running ? Rules.allowed_peers (peers) : new string[0];
            lan_allowed = {};
            foreach (var device in lan_device_list ()) {
                lan_allowed += device.ip;
            }

            // Who may connect, for each address we listen on
            var wanted = new HashTable<string, string> (str_hash, str_equal);
            if (sharing && running && allowed.length > 0 && Rules.is_ip (ip)) {
                wanted[ip] = string.joinv (";", allowed);
            }

            var lan_address = settings.get_string ("lan-address");
            if (settings.get_boolean ("lan-enabled") && lan_allowed.length > 0 && lan_address != ip
                && Rules.is_ip (lan_address)) {
                wanted[lan_address] = string.joinv (";", lan_allowed);
            }

            var old_status = status;
            var old_active = active;
            status = !sharing ? "off" : !running ? "no-tailscale" : allowed.length == 0 ? "no-devices" : "";
            active = wanted.contains (ip);

            foreach (var listen in proxies.get_keys_as_array ()) {
                if (!wanted.contains (listen)) {
                    proxies[listen].stop ();
                    proxies.remove (listen);
                }
            }

            foreach (var listen in wanted.get_keys ()) {
                var proxy = proxies[listen];
                if (proxy == null) {
                    proxy = new Proxy (listen, Rules.PORT, Path.build_filename (Environment.get_user_runtime_dir (), "pulse", "native"));
                    try {
                        proxy.start ();
                        proxies[listen] = proxy;
                    } catch (Error e) {
                        warning ("Sharing audio on %s: %s", listen, e.message);
                        if (listen == ip) {
                            active = false;
                            status = "failed";
                        }

                        continue;
                    }
                }

                proxy.allow (wanted[listen].split (";"));
            }

            try {
                yield apply_airplay ();
            } catch (Error e) {
                warning ("AirPlay: %s", e.message);
            }

            if (old_status != status || old_active != active) {
                announce ();
            }
        } while (apply_again);

        applying = false;
    }

    private async void reconnect_saved () {
        try {
            var root = Json.from_string (settings.get_string ("connections"));
            foreach (var element in root.get_array ().get_elements ()) {
                var entry = element.get_object ();
                try {
                    yield connect_device (entry.get_string_member_with_default ("peer", ""),
                                          entry.get_string_member_with_default ("kind", ""),
                                          entry.get_string_member_with_default ("remote", ""),
                                          entry.get_string_member_with_default ("latency", "balanced"), false);
                } catch (Error e) {
                    debug ("Connecting again: %s", e.message);
                }
            }
        } catch (Error e) {
            debug ("Saved connections: %s", e.message);
        }
    }

    private void remember (Tunnel tunnel, bool add) {
        var list = new Json.Array ();
        try {
            foreach (var element in Json.from_string (settings.get_string ("connections")).get_array ().get_elements ()) {
                var entry = element.get_object ();
                if (entry.get_string_member_with_default ("id", "") != tunnel.id) {
                    list.add_object_element (entry.ref ());
                }
            }
        } catch (Error e) {
            debug ("Saved connections: %s", e.message);
        }

        if (add) {
            var entry = new Json.Object ();
            entry.set_string_member ("id", tunnel.id);
            entry.set_string_member ("peer", tunnel.peer);
            entry.set_string_member ("kind", tunnel.kind);
            entry.set_string_member ("remote", tunnel.remote);
            entry.set_string_member ("latency", tunnel.latency);
            list.add_object_element (entry);
        }

        settings.set_string ("connections", to_text_array (list));
    }

    private void forget (string id) {
        var tunnel = new Tunnel ();
        tunnel.id = id;
        remember (tunnel, false);
    }

    private string tunnels_json () {
        var list = new Json.Array ();
        open_tunnels.foreach ((id, tunnel) => {
            var entry = new Json.Object ();
            entry.set_string_member ("id", tunnel.id);
            entry.set_string_member ("peer", tunnel.peer);
            entry.set_string_member ("name", tunnel.name);
            entry.set_string_member ("kind", tunnel.kind);
            entry.set_string_member ("remote", tunnel.remote);
            entry.set_string_member ("latency", tunnel.latency);
            list.add_object_element (entry);
        });
        return to_text_array (list);
    }

    private static string to_text_array (Json.Array list) {
        var node = new Json.Node (Json.NodeType.ARRAY);
        node.set_array (list);
        return Json.to_string (node, false);
    }

    private void announce () {
        if (announce_source != 0) {
            return;
        }

        announce_source = Idle.add (() => {
            announce_source = 0;
            var properties = new VariantBuilder (new VariantType ("a{sv}"));
            properties.add ("{sv}", "Sharing", new Variant.boolean (sharing));
            properties.add ("{sv}", "Active", new Variant.boolean (active));
            properties.add ("{sv}", "Status", new Variant.string (status));
            properties.add ("{sv}", "Tunnels", new Variant.string (tunnels));
            properties.add ("{sv}", "CastDevices", new Variant.string (cast.devices_json ()));
            properties.add ("{sv}", "CastState", new Variant.string (cast.state_json ()));
            properties.add ("{sv}", "CastShowNowPlaying", new Variant.boolean (cast_show_now_playing));
            properties.add ("{sv}", "LanEnabled", new Variant.boolean (lan_enabled));
            properties.add ("{sv}", "LanAddress", new Variant.string (lan_address));
            properties.add ("{sv}", "LanDevices", new Variant.string (lan_devices));
            properties.add ("{sv}", "AirplaySend", new Variant.boolean (airplay_send));
            properties.add ("{sv}", "AirplayReceive", new Variant.boolean (airplay_receive));
            try {
                bus.emit_signal (null, PATH, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                                 new Variant ("(sa{sv}as)", "com.oculusdesktop.AudioNetwork1", properties,
                                              (VariantBuilder?) null));
            } catch (Error e) {
                warning ("Announcing: %s", e.message);
            }

            changed ();
            return Source.REMOVE;
        });
    }
}
