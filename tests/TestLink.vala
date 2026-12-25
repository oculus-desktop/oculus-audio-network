/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

using AudioNetwork;

/* The connection to the sound system, and the proxy that stands in front of it */

private async void link_test () {
    var link = Support.link;
    assert_true (link.ready);

    var sinks = yield link.list_sinks ();
    string names = "";
    foreach (var sink in sinks) {
        names += "%s=%s;".printf (sink.name, sink.description);
    }

    assert_true (names.contains ("hw=Speakers;"));
    assert_true (names.contains ("hw2="));

    var sources = 0;
    var outputs = 0;
    foreach (var device in yield link.list_devices ()) {
        if (device.name == "hw.monitor") {
            assert_cmpstr (device.kind, CompareOperator.EQ, "source");
            assert_true (device.monitor);
            sources++;
        }

        if (device.name == "hw") {
            assert_cmpstr (device.kind, CompareOperator.EQ, "sink");
            assert_false (device.monitor);
            assert_cmpstr (device.description, CompareOperator.EQ, "Speakers");
            outputs++;
        }
    }

    assert_cmpint (sources, CompareOperator.EQ, 1);
    assert_cmpint (outputs, CompareOperator.EQ, 1);

    // Changes to the outputs are told
    int changes = 0;
    link.sinks_changed.connect (() => changes++);
    link.watch_outputs ();
    var module = yield link.load_module ("module-null-sink", "sink_name=third");
    assert_true (module != uint32.MAX);
    yield Support.until (() => changes > 0, "a new output was not told");
    yield Support.until_sink (link, "third", true);
    assert_true (yield link.unload_module (module));
    yield Support.until_sink (link, "third", false);
    assert_true ((yield link.load_module ("module-no-such-thing", "")) == uint32.MAX);

    assert_true (yield link.set_default_sink ("hw2"));
    yield Support.until_default (link, "hw2");

    // A program playing to an output can be seen and moved
    var loopback = yield link.load_module ("module-loopback", "source=hw2.monitor sink=hw");
    assert_true (loopback != uint32.MAX);
    var apps = new GenericArray<Link.App> ();
    for (int i = 0; apps.length == 0; i++) {
        assert_cmpint (i, CompareOperator.LT, 100);
        yield Support.sleep (50);
        apps = yield link.list_apps ();
    }

    assert_cmpstr (apps[0].name, CompareOperator.NE, "");
    assert_cmpint ((yield link.hints_on_sink ("hw")).length, CompareOperator.EQ, apps.length);
    assert_cmpint ((yield link.hints_on_sink ("no-such-output")).length, CompareOperator.EQ, 0);
    assert_false (yield link.move_app (apps[0].index, "nowhere"));
    assert_true (yield link.move_app (apps[0].index, "hw2"));
    for (int i = 0; (yield link.hints_on_sink ("hw2")).length == 0; i++) {
        assert_cmpint (i, CompareOperator.LT, 100);
        yield Support.sleep (50);
    }

    yield link.unload_module (loopback);

    // Nothing works once closed, and says so instead of failing
    link.close ();
    assert_false (link.ready);
    assert_cmpint ((yield link.list_devices ()).length, CompareOperator.EQ, 0);
    assert_cmpint ((yield link.list_sinks ()).length, CompareOperator.EQ, 0);
    assert_cmpint ((yield link.list_apps ()).length, CompareOperator.EQ, 0);
    assert_cmpint ((yield link.hints_on_sink ("hw")).length, CompareOperator.EQ, 0);
    assert_true ((yield link.load_module ("module-null-sink", "")) == uint32.MAX);
    assert_false (yield link.unload_module (1));
    assert_false (yield link.move_app (1, "hw"));
    assert_false (yield link.set_default_sink ("hw"));
    assert_cmpstr ((yield link.default_sink ()), CompareOperator.EQ, "");
    link.watch_outputs ();

    // One let go of while still connected must not take the program with it
    Link? dropped = new Link ();
    assert_true (yield dropped.open (null));
    dropped = null;
    yield Support.sleep (200);

    // Nobody there: given up on after a few seconds
    var absent = new Link ();
    assert_false (yield absent.open ("tcp:127.0.0.9:1"));
    assert_false (absent.ready);
    absent.close ();

    var bad = new Link ();
    assert_false (yield bad.open ("{not a server"));
    assert_false (bad.ready);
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
    assert_true (proxy.start ());
    SocketConnection? kept;
    assert_cmpstr ((yield ask ("127.0.0.4", 47130, "127.0.0.5", out kept)), CompareOperator.EQ, "");

    proxy.allow ({ "127.0.0.5" });
    assert_true (proxy.is_allowed ("127.0.0.5"));
    assert_false (proxy.is_allowed ("127.0.0.6"));
    assert_cmpstr ((yield ask ("127.0.0.4", 47130, "127.0.0.6", out kept)), CompareOperator.EQ, "");

    // Sixteen at once, no more
    var open = new GenericArray<SocketConnection> ();
    for (int i = 0; i < 16; i++) {
        assert_cmpstr ((yield ask ("127.0.0.4", 47130, "127.0.0.5", out kept)), CompareOperator.EQ, "hello");
        open.add (kept);
    }

    assert_cmpstr ((yield ask ("127.0.0.4", 47130, "127.0.0.5", out kept)), CompareOperator.EQ, "");
    open[0].close ();
    open.remove_index (0);
    yield Support.sleep (300);
    assert_cmpstr ((yield ask ("127.0.0.4", 47130, "127.0.0.5", out kept)), CompareOperator.EQ, "hello");
    kept.close ();

    proxy.stop ();
    assert_cmpstr ((yield ask ("127.0.0.4", 47130, "127.0.0.5", out kept)), CompareOperator.EQ, "");
    proxy.stop ();

    // The sound system is gone: the caller is let go
    var lost = new AudioNetwork.Proxy ("127.0.0.4", 47131, Support.test_path ("nothing"));
    lost.start ();
    lost.allow ({ "127.0.0.5" });
    assert_cmpstr ((yield ask ("127.0.0.4", 47131, "127.0.0.5", out kept)), CompareOperator.EQ, "");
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
    unowned TestSuite link_suite = Support.suite ("link");
    Support.add (link_suite, "sound-system", (done) => {
        link_test.begin (() => done ());
    });
    Support.add (link_suite, "proxy", (done) => {
        proxy_test.begin ((obj, res) => {
            try {
                proxy_test.end (res);
            } catch (Error e) {
                error ("%s", e.message);
            }

            done ();
        });
    });
}
