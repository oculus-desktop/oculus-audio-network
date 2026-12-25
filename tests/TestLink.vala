/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

using AudioNetwork;

/* The connection to the sound system, and the proxy that stands in front of it */

private async void link_test () {
    var link = yield Support.sound ();
    assert (link.ready);

    var sinks = yield link.list_sinks ();
    string names = "";
    foreach (var sink in sinks) {
        names += "%s=%s;".printf (sink.name, sink.description);
    }

    assert (names.contains ("hw=Speakers;") && names.contains ("hw2="));

    var sources = 0;
    var outputs = 0;
    foreach (var device in yield link.list_devices ()) {
        if (device.name == "hw.monitor") {
            assert (device.kind == "source" && device.monitor);
            sources++;
        }

        if (device.name == "hw") {
            assert (device.kind == "sink" && !device.monitor && device.description == "Speakers");
            outputs++;
        }
    }

    assert (sources == 1 && outputs == 1);

    // Changes to the outputs are told
    int changes = 0;
    link.sinks_changed.connect (() => changes++);
    link.watch_outputs ();
    var module = yield link.load_module ("module-null-sink", "sink_name=third");
    assert (module != uint32.MAX);
    yield Support.until (() => changes > 0, "a new output was not told");
    yield Support.until_sink (link, "third", true);
    assert (yield link.unload_module (module));
    yield Support.until_sink (link, "third", false);
    assert ((yield link.load_module ("module-no-such-thing", "")) == uint32.MAX);

    assert (yield link.set_default_sink ("hw2"));
    yield Support.until_default (link, "hw2");

    // A program playing to an output can be seen and moved
    var loopback = yield link.load_module ("module-loopback", "source=hw2.monitor sink=hw");
    assert (loopback != uint32.MAX);
    var apps = new GenericArray<Link.App> ();
    for (int i = 0; apps.length == 0; i++) {
        assert (i < 100);
        yield Support.sleep (50);
        apps = yield link.list_apps ();
    }

    assert (apps[0].name != "");
    assert ((yield link.hints_on_sink ("hw")).length == apps.length);
    assert ((yield link.hints_on_sink ("no-such-output")).length == 0);
    assert (!(yield link.move_app (apps[0].index, "nowhere")));
    assert (yield link.move_app (apps[0].index, "hw2"));
    for (int i = 0; (yield link.hints_on_sink ("hw2")).length == 0; i++) {
        assert (i < 100);
        yield Support.sleep (50);
    }

    yield link.unload_module (loopback);

    // Nothing works once closed, and says so instead of failing
    link.close ();
    assert (!link.ready);
    assert ((yield link.list_devices ()).length == 0 && (yield link.list_sinks ()).length == 0);
    assert ((yield link.list_apps ()).length == 0 && (yield link.hints_on_sink ("hw")).length == 0);
    assert ((yield link.load_module ("module-null-sink", "")) == uint32.MAX);
    assert (!(yield link.unload_module (1)) && !(yield link.move_app (1, "hw")));
    assert (!(yield link.set_default_sink ("hw")) && (yield link.default_sink ()) == "");
    link.watch_outputs ();

    // One let go of while still connected must not take the program with it
    Link? dropped = new Link ();
    assert (yield dropped.open (null));
    dropped = null;
    yield Support.sleep (200);

    // Nobody there: given up on after a few seconds
    var absent = new Link ();
    assert (!(yield absent.open ("tcp:127.0.0.9:1")) && !absent.ready);
    absent.close ();

    var bad = new Link ();
    assert (!(yield bad.open ("{not a server")) && !bad.ready);
    bad.close ();
}

/* What comes back through a connection to @address:@port from @from, or "" if it is closed on us */
private async string ask (string address, uint16 port, string from, out SocketConnection? keep) {
    keep = null;
    try {
        var client = new SocketClient ();
        client.local_address = new InetSocketAddress.from_string (from, 0);
        var connection = yield client.connect_async (new InetSocketAddress.from_string (address, port));
        yield connection.output_stream.write_all_async ("hello".data, Priority.DEFAULT, null, null);
        var buffer = new uint8[64];
        var got = yield connection.input_stream.read_async (buffer);
        if (got <= 0) {
            return "";
        }

        keep = connection;
        buffer[got] = 0;
        return ((string) buffer).dup ();
    } catch (Error e) {
        return "";
    }
}

private async void proxy_test () throws Error {
    // Stands in for the sound system's own socket: answers with what it was sent
    var path = Support.test_path ("upstream");
    var upstream = new SocketService ();
    upstream.add_address (new UnixSocketAddress (path), SocketType.STREAM, SocketProtocol.DEFAULT, null, null);
    upstream.incoming.connect ((connection) => {
        echo.begin (connection);
        return true;
    });
    upstream.start ();

    var proxy = new AudioNetwork.Proxy ("127.0.0.4", 47130, path);
    assert (proxy.start ());
    SocketConnection? kept;
    assert ((yield ask ("127.0.0.4", 47130, "127.0.0.5", out kept)) == "");

    proxy.allow ({ "127.0.0.5" });
    assert (proxy.is_allowed ("127.0.0.5") && !proxy.is_allowed ("127.0.0.6"));
    assert ((yield ask ("127.0.0.4", 47130, "127.0.0.6", out kept)) == "");

    // Sixteen at once, no more
    var open = new GenericArray<SocketConnection> ();
    for (int i = 0; i < 16; i++) {
        assert ((yield ask ("127.0.0.4", 47130, "127.0.0.5", out kept)) == "hello");
        open.add (kept);
    }

    assert ((yield ask ("127.0.0.4", 47130, "127.0.0.5", out kept)) == "");
    open[0].close ();
    open.remove_index (0);
    yield Support.sleep (300);
    assert ((yield ask ("127.0.0.4", 47130, "127.0.0.5", out kept)) == "hello");
    kept.close ();

    proxy.stop ();
    assert ((yield ask ("127.0.0.4", 47130, "127.0.0.5", out kept)) == "");
    proxy.stop ();

    // The sound system is gone: the caller is let go
    var lost = new AudioNetwork.Proxy ("127.0.0.4", 47131, Support.test_path ("nothing"));
    lost.start ();
    lost.allow ({ "127.0.0.5" });
    assert ((yield ask ("127.0.0.4", 47131, "127.0.0.5", out kept)) == "");
    lost.stop ();
    upstream.stop ();
}

private async void echo (SocketConnection connection) {
    var buffer = new uint8[64];
    try {
        ssize_t got;
        while ((got = yield connection.input_stream.read_async (buffer)) > 0) {
            yield connection.output_stream.write_all_async (buffer[0:got], Priority.DEFAULT, null, null);
        }
    } catch (Error e) {
    }
}

public void add_link_tests () {
    Test.add_func ("/link/sound-system", () => Support.run ((done) => {
        link_test.begin (() => done ());
    }));
    Test.add_func ("/link/proxy", () => Support.run ((done) => {
        proxy_test.begin ((obj, res) => {
            try {
                proxy_test.end (res);
            } catch (Error e) {
                error ("%s", e.message);
            }

            done ();
        });
    }));
}
