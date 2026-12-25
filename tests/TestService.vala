/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

using AudioNetwork;

/* com.oculusdesktop.AudioNetwork1. This computer is 127.0.0.2 on the "tailnet"; the other one is 127.0.0.3, a second
 * door into the private sound server. */

private const string ME = "127.0.0.2";
private const string OTHER = "127.0.0.3";

private string peers (bool online) {
    return """[{"name":"laptop","ip":"%s","online":%s,"owner":true},
        {"name":"friend","ip":"127.0.0.9","online":true,"owner":false}]""".printf (OTHER, online.to_string ());
}

private async bool reachable (string address, string from) {
    try {
        var client = new SocketClient ();
        client.local_address = new InetSocketAddress.from_string (from, 0);
        var connection = yield client.connect_async (new InetSocketAddress.from_string (address, Rules.PORT));
        var cancel = new Cancellable ();
        var timer = Timeout.add (300, () => {
            cancel.cancel ();
            return Source.REMOVE;
        });
        try {
            // Refused connections are closed at once; accepted ones wait for us to speak
            var buffer = new uint8[4];
            var got = yield connection.input_stream.read_async (buffer, Priority.DEFAULT, cancel);
            Source.remove (timer);
            return got > 0;
        } catch (IOError.CANCELLED e) {
            return true;
        }
    } catch (Error e) {
        return false;
    }
}

private void refused_as (Error e, string message) {
    if (!e.message.contains (message)) {
        error ("\"%s\", not \"%s\"", e.message, message);
    }
}

private async void service_test () throws Error {
    var link = yield Support.sound ();
    var settings = new Settings ("com.oculusdesktop.audionetwork");
    var service = new Service (Support.bus ());

    var properties = new HashTable<string, Variant> (str_hash, str_equal);
    Support.bus ().signal_subscribe (null, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                                     "/com/oculusdesktop/AudioNetwork1", null, DBusSignalFlags.NONE,
                                     (c, s, p, i, n, parameters) => {
        var iter = parameters.get_child_value (1).iterator ();
        string key;
        Variant value;
        while (iter.next ("{sv}", out key, out value)) {
            properties[key] = value;
        }
    });

    assert (service.api_version == 1 && !service.sharing && !service.active && service.status == "off");
    assert (service.tunnels == "[]" && service.cast_devices == "[]" && service.cast_show_now_playing);

    // Saved from before: one that can be connected again, one for a device that is not ours any more
    settings.set_string ("connections", """[{"id":"old","peer":"127.0.0.3","kind":"source","remote":"hw.monitor",
        "latency":"low"},{"id":"gone","peer":"127.0.0.77","kind":"sink","remote":"hw"}]""");
    // The other computer's door
    assert ((yield link.load_module ("module-native-protocol-tcp",
                                     "listen=%s port=4713 auth-anonymous=1".printf (OTHER))) != uint32.MAX);
    yield Support.fake ("SetTailscale", new Variant ("(sss)", "Running", ME, peers (true)));
    yield service.start ();
    assert (service.status == "off" && !service.active);
    assert (service.tunnels.contains ("oculus-net.laptop.hw-monitor"));
    assert (!service.tunnels.contains ("127.0.0.77"));

    // Sharing: only the user's own online devices get in
    yield service.enable_sharing (true);
    assert (settings.get_boolean ("share-enabled") && service.sharing && service.active && service.status == "");
    assert (yield reachable (ME, OTHER));
    assert (!(yield reachable (ME, "127.0.0.9")));
    yield Support.until (() => properties["Active"] != null && properties["Active"].get_boolean (), "announced");
    assert (properties["Sharing"].get_boolean () && properties["Status"].get_string () == "");
    yield service.enable_sharing (true);

    // Tailscale going down or the device going offline ends it at once
    yield Support.fake ("SetTailscale", new Variant ("(sss)", "Stopped", ME, peers (true)));
    yield Support.until (() => service.status == "no-tailscale", "Tailscale down");
    assert (!service.active && !(yield reachable (ME, OTHER)));
    yield Support.fake ("SetTailscale", new Variant ("(sss)", "Running", ME, peers (false)));
    yield Support.until (() => service.status == "no-devices", "no devices");
    assert (!service.active);
    yield Support.fake ("SetTailscale", new Variant ("(sss)", "Running", ME, peers (true)));
    yield Support.until (() => service.active, "back");

    yield service.enable_sharing (false);
    assert (service.status == "off" && !service.active && !(yield reachable (ME, OTHER)));

    // Something else has the port: it says so
    var squatter = new SocketService ();
    squatter.add_address (new InetSocketAddress.from_string (ME, Rules.PORT), SocketType.STREAM, SocketProtocol.TCP, null,
                          null);
    Test.expect_message ("oculus-audio-network", LogLevelFlags.LEVEL_WARNING, "*Sharing audio on *");
    yield service.enable_sharing (true);
    Test.assert_expected_messages ();
    assert (service.status == "failed" && !service.active);
    squatter.stop ();
    squatter.close ();
    yield service.enable_sharing (false);

    // What another computer offers
    var reply = Support.json (yield service.list_remote (OTHER));
    var offered = reply.get_array ();
    var found = false;
    foreach (var element in offered.get_elements ()) {
        var entry = element.get_object ();
        if (entry.get_string_member ("name") == "hw") {
            found = entry.get_string_member ("kind") == "sink" && entry.get_string_member ("description") == "Speakers"
                && !entry.get_boolean_member ("monitor");
        }
    }

    assert (found);
    try {
        yield service.list_remote ("127.0.0.9");
        assert_not_reached ();
    } catch (Error e) {
        refused_as (e, "Not one of your devices");
    }
    try {
        yield service.list_remote ("nonsense");
        assert_not_reached ();
    } catch (Error e) {
        refused_as (e, "Not one of your devices");
    }

    // Bringing a device in, and keeping it for next time
    var id = yield service.connect_device (OTHER, "sink", "hw", "balanced", true);
    assert (id == "oculus-net.laptop.hw");
    assert ((yield service.connect_device (OTHER, "sink", "hw", "balanced", true)) == id);
    yield Support.until_sink (link, id, true);
    var tunnels = Support.json (service.tunnels);
    assert (tunnels.get_array ().get_length () == 2);
    assert (settings.get_string ("connections").contains ("\"id\":\"oculus-net.laptop.hw\""));
    try {
        yield service.connect_device ("127.0.0.9", "sink", "hw", "low", false);
        assert_not_reached ();
    } catch (Error e) {
        refused_as (e, "Not one of your");
    }
    try {
        yield service.connect_device (OTHER, "sink", "bad name", "low", false);
        assert_not_reached ();
    } catch (Error e) {
        refused_as (e, "cannot be connected");
    }

    // A program can be sent to it and brought home again
    // The tunnels have streams of their own, so ours is the one that was not there before
    var before = new GenericSet<uint> (direct_hash, direct_equal);
    foreach (var app in yield link.list_apps ()) {
        before.add (app.index);
    }

    var loopback = yield link.load_module ("module-loopback", "source=hw2.monitor sink=hw");
    uint index = uint.MAX;
    var tries = 0;
    for (; index == uint.MAX; tries++) {
        assert (tries < 100);
        yield Support.sleep (50);
        var listed = Support.json (yield service.list_apps ());
        foreach (var element in listed.get_array ().get_elements ()) {
            var found_index = (uint) element.get_object ().get_int_member ("index");
            if (!before.contains (found_index)) {
                index = found_index;
            }
        }
    }

    yield service.move_app (index, id);
    for (tries = 0; (yield link.hints_on_sink (id)).length == 0; tries++) {
        assert (tries < 100);
        yield Support.sleep (50);
    }

    yield service.move_app_back (index);
    for (tries = 0; (yield link.hints_on_sink (id)).length != 0; tries++) {
        assert (tries < 100);
        yield Support.sleep (50);
    }

    try {
        yield service.move_app (index, "oculus-net.laptop.hw-monitor");
        assert_not_reached ();
    } catch (Error e) {
        refused_as (e, "Not a connected output");
    }
    try {
        yield service.move_app (index, "none");
        assert_not_reached ();
    } catch (Error e) {
        refused_as (e, "Not a connected output");
    }
    try {
        yield service.move_app (999999, id);
        assert_not_reached ();
    } catch (Error e) {
        refused_as (e, "could not be moved");
    }
    try {
        yield service.move_app_back (999999);
        assert_not_reached ();
    } catch (Error e) {
        refused_as (e, "could not be moved");
    }
    yield link.unload_module (loopback);

    yield service.disconnect_device (id);
    yield Support.until_sink (link, id, false);
    assert (!service.tunnels.contains ("\"oculus-net.laptop.hw\""));
    assert (!settings.get_string ("connections").contains ("\"oculus-net.laptop.hw\""));

    // Devices on the local network, added by hand
    try {
        yield service.add_lan_device ("x", "not an address");
        assert_not_reached ();
    } catch (Error e) {
        refused_as (e, "Not an address");
    }
    try {
        yield service.set_lan (true, "");
        assert_not_reached ();
    } catch (Error e) {
        refused_as (e, "Choose an address");
    }
    yield service.add_lan_device ("Old name", "127.0.0.6");
    yield service.add_lan_device ("Kitchen PC", "127.0.0.6");
    yield service.add_lan_device ("", "127.0.0.7");
    assert (service.lan_devices == """[{"name":"Kitchen-PC","ip":"127.0.0.6"},{"name":"127.0.0.7","ip":"127.0.0.7"}]""");
    assert (!service.lan_enabled);
    yield service.set_lan (true, "127.0.0.8");
    assert (service.lan_enabled && service.lan_address == "127.0.0.8");
    assert (yield reachable ("127.0.0.8", "127.0.0.6"));
    assert (!(yield reachable ("127.0.0.8", OTHER)));
    yield service.remove_lan_device ("127.0.0.6");
    assert (!service.lan_devices.contains ("127.0.0.6"));
    assert (!(yield reachable ("127.0.0.8", "127.0.0.6")));
    yield service.set_lan (false, "");
    assert (!service.lan_enabled && service.lan_address == "127.0.0.8");
    assert (!(yield reachable ("127.0.0.8", "127.0.0.7")));
    settings.set_string ("lan-devices", "nonsense");
    yield service.remove_lan_device ("127.0.0.7");
    assert (service.lan_devices == "[]");

    assert ((yield service.list_addresses ()) == """["192.168.7.20","10.1.2.3"]""");

    // AirPlay: a receiver runs only while receiving is on
    assert (service.airplay_receiver_available && !service.airplay_send && !service.airplay_receive);
    Test.expect_message ("oculus-audio-network", LogLevelFlags.LEVEL_WARNING, "*AirPlay speakers");
    yield service.set_airplay (true, true);
    Test.assert_expected_messages ();
    assert (service.airplay_send && service.airplay_receive);
    yield Support.until (() => Support.read ("shairport.log").contains ("-o pw"), "receiver started");
    var pid = int.parse (Support.read ("shairport.log").split (" ")[0]);
    assert (Posix.kill (pid, 0) == 0);
    yield service.set_airplay (false, false);
    yield Support.until (() => Posix.kill (pid, 0) != 0, "receiver stopped");

    // Casting goes through here: by hand, then timing and titles
    assert_add_cast (service);
    service.set_cast_track_timing ("cast-127-0-0-1", 1.5);
    assert (service.cast_devices.contains ("\"timing\":1.5"));
    service.set_cast_show_now_playing (false);
    assert (!service.cast_show_now_playing);
    try {
        yield service.start_cast ("cast-none", "audio");
        assert_not_reached ();
    } catch (Error e) {
        refused_as (e, "Not a device");
    }
    yield service.stop_cast ();
    assert (service.cast_state.contains ("\"state\":\"\""));
    service.remove_cast_device ("cast-127-0-0-1");
    assert (service.cast_devices == "[]");
}

private void assert_add_cast (Service service) throws Error {
    service.add_cast_device ("Bedroom", "127.0.0.1");
    assert (service.cast_devices.contains ("\"id\":\"cast-127-0-0-1\",\"name\":\"Bedroom\""));
}

/* The built program: it takes its name, serves both interfaces and leaves cleanly */
private async void daemon_test () throws Error {
    var link = yield Support.sound ();
    var daemon = new Subprocess (SubprocessFlags.NONE, Environment.get_variable ("DAEMON"));
    var bus = Support.bus ();
    var owned_name = false;
    for (int i = 0; !owned_name; i++) {
        assert (i < 100);
        yield Support.sleep (50);
        var reply = yield bus.call ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                                    "NameHasOwner", new Variant ("(s)", "com.oculusdesktop.AudioNetwork1"), null,
                                    DBusCallFlags.NONE, 2000);
        reply.get ("(b)", out owned_name);
    }

    var reply = yield bus.call ("com.oculusdesktop.AudioNetwork1", "/com/oculusdesktop/AudioNetwork1",
                                "org.freedesktop.DBus.Properties", "Get",
                                new Variant ("(ss)", "com.oculusdesktop.AudioNetwork1", "Status"), null,
                                DBusCallFlags.NONE, 5000);
    assert (reply.get_child_value (0).get_variant ().get_string () == "off");
    reply = yield bus.call ("com.oculusdesktop.AudioNetwork1", "/com/oculusdesktop/AudioEnhance1",
                            "com.oculusdesktop.AudioEnhance1", "ListOutputs", null, null, DBusCallFlags.NONE, 8000);
    assert (reply.get_child_value (0).get_string ().contains ("\"name\":\"hw\""));

    // A second one cannot have the name and ends with a failure
    var second = new Subprocess (SubprocessFlags.STDERR_PIPE, Environment.get_variable ("DAEMON"));
    string? errors;
    yield second.communicate_utf8_async (null, null, null, out errors);
    assert (second.get_exit_status () == 1 && errors.contains ("Could not get the name"));

    daemon.send_signal (Posix.Signal.TERM);
    yield daemon.wait_async ();
    assert (daemon.get_if_exited () && daemon.get_exit_status () == 0);
    link.close ();
}

public void add_service_tests () {
    Test.add_func ("/service/sharing", () => Support.run ((done) => {
        service_test.begin ((obj, res) => {
            try {
                service_test.end (res);
            } catch (Error e) {
                error ("%s", e.message);
            }

            done ();
        });
    }));
    Test.add_func ("/daemon/program", () => Support.run ((done) => {
        daemon_test.begin ((obj, res) => {
            try {
                daemon_test.end (res);
            } catch (Error e) {
                error ("%s", e.message);
            }

            done ();
        });
    }));
}
