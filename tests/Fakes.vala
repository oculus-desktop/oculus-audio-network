/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

/* The other services the daemon talks to, on the test's private bus: Tailscale, Avahi, NetworkManager, the screen cast
 * portal and music players. The tests steer them through com.oculusdesktop.TestFakes. */

private DBusConnection bus;

private void changed (DBusConnection on, string path, string iface, string name, Variant value) {
    var properties = new VariantBuilder (new VariantType ("a{sv}"));
    properties.add ("{sv}", name, value);
    try {
        on.emit_signal (null, path, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                        new Variant ("(sa{sv}as)", iface, properties, (VariantBuilder?) null));
    } catch (Error e) {
        error ("%s", e.message);
    }
}

[DBus (name = "com.oculusdesktop.Tailscale1")]
public class FakeTailscale : Object {
    public string state { owned get; set; default = "Stopped"; }
    [DBus (name = "SelfIP")]
    public string self_ip { owned get; set; default = ""; }
    public string peers { owned get; set; default = "[]"; }
}

[DBus (name = "org.freedesktop.Avahi.Server")]
public class FakeAvahi : Object {
    /* service name -> "address port aprotocol record record ..." */
    [DBus (visible = false)]
    public HashTable<string, string> services = new HashTable<string, string> (str_hash, str_equal);

    public ObjectPath service_browser_new (int iface, int protocol, string type, string domain, uint flags) throws Error {
        return new ObjectPath ("/browser");
    }

    public void resolve_service (int iface, int protocol, string name, string type, string domain, int aprotocol,
                                 uint flags, out int out_iface, out int out_protocol, out string out_name,
                                 out string out_type, out string out_domain, out string host, out int out_aprotocol,
                                 out string address, out uint16 port,
                                 [DBus (signature = "aay")] out Variant texts, out uint out_flags) throws Error {
        if (!services.contains (name)) {
            throw new IOError.NOT_FOUND ("No such service");
        }

        var words = services[name].split (" ");
        out_iface = iface;
        out_protocol = protocol;
        out_name = name;
        out_type = type;
        out_domain = domain;
        host = "device.local";
        address = words[0];
        port = (uint16) int.parse (words[1]);
        out_aprotocol = int.parse (words[2]);
        var list = new VariantBuilder (new VariantType ("aay"));
        for (int i = 3; i < words.length; i++) {
            var bytes = new VariantBuilder (new VariantType ("ay"));
            var record = words[i].replace ("_", " ");
            foreach (var byte in record.data) {
                bytes.add ("y", byte);
            }

            list.add_value (bytes.end ());
        }

        texts = list.end ();
        out_flags = 0;
    }
}

[DBus (name = "org.freedesktop.NetworkManager")]
public class FakeNetworkManager : Object {
    private ObjectPath primary = new ObjectPath ("/");
    public ObjectPath primary_connection {
        owned get { return primary; }
        set { primary = value; }
    }
}

[DBus (name = "org.freedesktop.NetworkManager.Connection.Active")]
public class FakeConnection : Object {
    public string id { owned get; set; default = ""; }
}

[DBus (name = "org.freedesktop.portal.ScreenCast")]
public class FakePortal : Object {
    /* "ok", or the step that is to fail and how: "Start:1", "CreateSession:2", "Start:empty" */
    [DBus (visible = false)]
    public string mode = "ok";
    [DBus (visible = false)]
    public string calls = "";

    private ObjectPath answer (BusName sender, HashTable<string, Variant> options, string step, VariantBuilder results) {
        calls += step + " ";
        var token = options["handle_token"].get_string ();
        var path = "/org/freedesktop/portal/desktop/request/%s/%s".printf (
            ((string) sender).substring (1).replace (".", "_"), token);
        uint code = 0;
        if (mode.has_prefix (step + ":") && mode != step + ":empty") {
            code = (uint) int.parse (mode.split (":")[1]);
        }

        // A desktop that never answers
        if (mode == step + ":silent") {
            return new ObjectPath (path);
        }

        var reply = new Variant ("(ua{sv})", code, results);
        Idle.add (() => {
            try {
                bus.emit_signal (null, path, "org.freedesktop.portal.Request", "Response", reply);
            } catch (Error e) {
                error ("%s", e.message);
            }

            return Source.REMOVE;
        });
        return new ObjectPath (path);
    }

    public ObjectPath create_session (HashTable<string, Variant> options, BusName sender) throws Error {
        var results = new VariantBuilder (new VariantType ("a{sv}"));
        results.add ("{sv}", "session_handle", new Variant.string ("/session/one"));
        return answer (sender, options, "CreateSession", results);
    }

    public ObjectPath select_sources (ObjectPath session, HashTable<string, Variant> options, BusName sender)
            throws Error {
        return answer (sender, options, "SelectSources", new VariantBuilder (new VariantType ("a{sv}")));
    }

    public ObjectPath start (ObjectPath session, string parent, HashTable<string, Variant> options, BusName sender)
            throws Error {
        var results = new VariantBuilder (new VariantType ("a{sv}"));
        var streams = new VariantBuilder (new VariantType ("a(ua{sv})"));
        if (mode != "Start:empty") {
            streams.add ("(ua{sv})", 42, new VariantBuilder (new VariantType ("a{sv}")));
        }

        results.add ("{sv}", "streams", streams.end ());
        return answer (sender, options, "Start", results);
    }

    /* The "screen": a pipe that holds a line of text, for the encoder to pass on */
    public UnixInputStream open_pipe_wire_remote (ObjectPath session, HashTable<string, Variant> options)
            throws Error {
        calls += "OpenPipeWireRemote ";
        int[] fds = new int[2];
        Unix.open_pipe (fds, 0);
        var text = "picture of the screen";
        Posix.write (fds[1], text, text.length);
        Posix.close (fds[1]);
        return new UnixInputStream (fds[0], true);
    }
}

[DBus (name = "org.freedesktop.portal.Session")]
public class FakeSession : Object {
    [DBus (visible = false)]
    public FakePortal portal;

    public void close () throws Error {
        portal.calls += "Close ";
    }
}

[DBus (name = "org.mpris.MediaPlayer2")]
public class FakePlayerRoot : Object {
    public string identity { owned get; set; default = ""; }
    public string desktop_entry { owned get; set; default = ""; }
}

[DBus (name = "org.mpris.MediaPlayer2.Player")]
public class FakePlayer : Object {
    public string playback_status { owned get; set; default = "Stopped"; }
    private HashTable<string, Variant> data = new HashTable<string, Variant> (str_hash, str_equal);
    public HashTable<string, Variant> metadata {
        owned get { return data; }
        set { data = value; }
    }
}

private class PlayerHandle {
    public DBusConnection connection;
    public FakePlayer player;
}

[DBus (name = "com.oculusdesktop.TestFakes")]
public class Control : Object {
    [DBus (visible = false)]
    public FakeTailscale tailscale = new FakeTailscale ();
    [DBus (visible = false)]
    public FakeAvahi avahi = new FakeAvahi ();
    [DBus (visible = false)]
    public FakeNetworkManager network = new FakeNetworkManager ();
    [DBus (visible = false)]
    public FakeConnection connection = new FakeConnection ();
    [DBus (visible = false)]
    public FakePortal portal = new FakePortal ();
    private HashTable<string, PlayerHandle> players = new HashTable<string, PlayerHandle> (str_hash, str_equal);

    public void set_tailscale (string state, string self_ip, string peers) throws Error {
        tailscale.state = state;
        tailscale.self_ip = self_ip;
        tailscale.peers = peers;
        var properties = new VariantBuilder (new VariantType ("a{sv}"));
        properties.add ("{sv}", "State", new Variant.string (state));
        properties.add ("{sv}", "SelfIP", new Variant.string (self_ip));
        properties.add ("{sv}", "Peers", new Variant.string (peers));
        bus.emit_signal (null, "/com/oculusdesktop/Tailscale1", "org.freedesktop.DBus.Properties", "PropertiesChanged",
                         new Variant ("(sa{sv}as)", "com.oculusdesktop.Tailscale1", properties, (VariantBuilder?) null));
    }

    public void add_service (string name, string record) throws Error {
        avahi.services[name] = record;
        bus.emit_signal (null, "/browser", "org.freedesktop.Avahi.ServiceBrowser", "ItemNew",
                         new Variant ("(iisssu)", 1, 0, name, "_googlecast._tcp", "local", 0));
    }

    public void remove_service (string name) throws Error {
        bus.emit_signal (null, "/browser", "org.freedesktop.Avahi.ServiceBrowser", "ItemRemove",
                         new Variant ("(iisssu)", 1, 0, name, "_googlecast._tcp", "local", 0));
    }

    public void set_network (string id) throws Error {
        connection.id = id;
        var path = new ObjectPath (id == "" ? "/" : "/connection/one");
        network.primary_connection = path;
        changed (bus, "/org/freedesktop/NetworkManager", "org.freedesktop.NetworkManager", "PrimaryConnection",
                 new Variant.object_path (path));
    }

    public void set_portal (string mode) throws Error {
        portal.mode = mode;
        portal.calls = "";
    }

    public string portal_calls () throws Error {
        return portal.calls;
    }

    public void add_player (string name, string identity, string desktop_entry) throws Error {
        var handle = new PlayerHandle ();
        handle.connection = new DBusConnection.for_address_sync (
            Environment.get_variable ("DBUS_SESSION_BUS_ADDRESS"),
            DBusConnectionFlags.AUTHENTICATION_CLIENT | DBusConnectionFlags.MESSAGE_BUS_CONNECTION);
        var root = new FakePlayerRoot ();
        root.identity = identity;
        root.desktop_entry = desktop_entry;
        handle.player = new FakePlayer ();
        handle.connection.register_object ("/org/mpris/MediaPlayer2", root);
        handle.connection.register_object ("/org/mpris/MediaPlayer2", handle.player);
        players[name] = handle;
        Bus.own_name_on_connection (handle.connection, "org.mpris.MediaPlayer2." + name, BusNameOwnerFlags.NONE);
    }

    /* @artist: names separated by ";" become a list, as the specification has it; "=name" is a single text */
    public void set_player (string name, string status, string title, string artist, string album, string art)
            throws Error {
        var handle = players[name];
        var data = new HashTable<string, Variant> (str_hash, str_equal);
        if (title != "") {
            data["xesam:title"] = new Variant.string (title);
        }

        data["xesam:album"] = new Variant.string (album);
        data["mpris:artUrl"] = new Variant.string (art);
        data["mpris:trackid"] = new Variant.object_path ("/track");
        data["xesam:artist"] = artist.has_prefix ("=") ? new Variant.string (artist.substring (1))
            : new Variant.strv (artist.split (";"));
        handle.player.metadata = data;
        handle.player.playback_status = status;
        var properties = new VariantBuilder (new VariantType ("a{sv}"));
        var meta = new VariantBuilder (new VariantType ("a{sv}"));
        data.foreach ((key, value) => meta.add ("{sv}", key, value));
        properties.add ("{sv}", "PlaybackStatus", new Variant.string (status));
        properties.add ("{sv}", "Metadata", meta.end ());
        handle.connection.emit_signal (null, "/org/mpris/MediaPlayer2", "org.freedesktop.DBus.Properties",
                                       "PropertiesChanged", new Variant ("(sa{sv}as)",
                                       "org.mpris.MediaPlayer2.Player", properties, (VariantBuilder?) null));
    }

    public void remove_player (string name) throws Error {
        players[name].connection.close_sync ();
        players.remove (name);
    }
}

public int main () {
    try {
        bus = Bus.get_sync (BusType.SESSION);
        var control = new Control ();
        bus.register_object ("/com/oculusdesktop/Tailscale1", control.tailscale);
        bus.register_object ("/", control.avahi);
        bus.register_object ("/org/freedesktop/NetworkManager", control.network);
        bus.register_object ("/connection/one", control.connection);
        bus.register_object ("/org/freedesktop/portal/desktop", control.portal);
        var session = new FakeSession ();
        session.portal = control.portal;
        bus.register_object ("/session/one", session);
        bus.register_object ("/fakes", control);
        foreach (var name in new string[] { "com.oculusdesktop.tailscale", "org.freedesktop.Avahi",
                                            "org.freedesktop.NetworkManager", "org.freedesktop.portal.Desktop",
                                            "com.oculusdesktop.TestFakes" }) {
            Bus.own_name_on_connection (bus, name, BusNameOwnerFlags.NONE);
        }
    } catch (Error e) {
        printerr ("Fakes: %s\n", e.message);
        return 1;
    }

    new MainLoop ().run ();
    return 0;
}
