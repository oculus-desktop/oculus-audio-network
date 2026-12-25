/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

using AudioNetwork;

/* Casting, to a fake device on the loopback with a fake encoder */

private Json.Object state (Cast cast) {
    return Support.json (cast.state_json ()).get_object ();
}

private string field (Cast cast, string name) {
    return state (cast).get_string_member (name);
}

private string track_title (Cast cast) {
    var now = state (cast);
    return now.has_member ("track") ? now.get_object_member ("track").get_string_member ("title") : "";
}

private async void until_idle (Cast cast, string error_text) {
    yield Support.until (() => field (cast, "state") == "" && field (cast, "device") == "", "cast ended", 15);
    if (field (cast, "error") != error_text) {
        error ("\"%s\", not \"%s\"", field (cast, "error"), error_text);
    }
}

private class Response {
    public uint status;
    public string type = "";
    public uint8[] body = {};
}

/* The status and the first @want bytes of what is at @url, asked for from @from */
private async Response fetch (string url, int want = 0, string from = "127.0.0.1") {
    var response = new Response ();
    var session = (Soup.Session) Object.new (typeof (Soup.Session), "local-address",
                                             new InetSocketAddress.from_string (from, 0), "timeout", 10);
    var message = new Soup.Message ("GET", url);
    try {
        var stream = yield session.send_async (message, Priority.DEFAULT, null);
        response.type = message.response_headers.get_content_type (null) ?? "";
        var all = new ByteArray ();
        while (want == 0 || all.len < want) {
            var chunk = yield stream.read_bytes_async (4096);
            if (chunk.get_size () == 0) {
                break;
            }

            all.append (chunk.get_data ());
        }

        response.body = all.steal ();
    } catch (Error e) {
        error ("%s: %s", url, e.message);
    }

    session.abort ();
    response.status = message.status_code;
    return response;
}

private Json.Object queued (FakeCastDevice device, string type) {
    return device.last (type).get_array_member ("items").get_object_element (0).get_object_member ("media");
}

private string title_of (Json.Object media) {
    return media.get_object_member ("metadata").get_string_member ("title");
}

private string art_of (Json.Object media) {
    var metadata = media.get_object_member ("metadata");
    return metadata.has_member ("images") ? metadata.get_array_member ("images").get_object_element (0)
        .get_string_member ("url") : "";
}

private async Cast make_cast (Link link) {
    var settings = new Settings ("com.oculusdesktop.audionetwork");
    foreach (var key in new string[] { "cast-devices", "cast-track-timing", "cast-show-now-playing" }) {
        settings.reset (key);
    }

    var cast = new Cast (Support.bus (), settings);
    var mpris = new Mpris (Support.bus ());
    cast.use_mpris (mpris);
    yield mpris.watch ();
    cast.use_link (link);
    return cast;
}

/* Announces the fake device as Avahi does, and waits for it */
private async string discover (Cast cast, FakeCastDevice device) {
    yield Support.fake ("AddService", new Variant ("(ss)", "Chromecast-abc",
                                                   "127.0.0.1 %u 0 fn=Living_Room md=Chromecast id=abc".printf (device.port)));
    yield Support.until (() => cast.devices_json ().contains ("cast-abc"), "found");
    return "cast-abc";
}

private async void devices_test () throws Error {
    var link = Support.link;
    var settings = new Settings ("com.oculusdesktop.audionetwork");
    settings.set_string ("cast-devices", """[{"name":"Saved","ip":"127.0.0.20"},{"name":"Broken","ip":"x"}]""");
    var cast = new Cast (Support.bus (), settings);
    int changes = 0;
    cast.changed.connect (() => changes++);
    cast.start_discovery ();
    assert_true (cast.devices_json ().contains ("\"id\":\"cast-127-0-0-20\",\"name\":\"Saved\""));
    assert_false (cast.devices_json ().contains ("Broken"));

    // Found on the network: IPv4 only, with the name it gives itself
    yield Support.fake ("AddService", new Variant ("(ss)", "v6", "::1 8009 1 fn=Six id=six"));
    yield Support.fake ("AddService", new Variant ("(ss)", "plain", "127.0.0.21 0 0"));
    yield Support.fake ("AddService", new Variant ("(ss)", "Chromecast-abc", "127.0.0.22 9000 0 fn=Living_Room md=TV id=abc"));
    yield Support.until (() => cast.devices_json ().contains ("cast-abc") && cast.devices_json ().contains ("cast-plain"),
                         "found");
    var list = Support.json (cast.devices_json ()).get_array ();
    assert_true (list.get_length () == 3);
    var first = list.get_object_element (0);
    assert_cmpstr (first.get_string_member ("name"), CompareOperator.EQ, "Living Room");
    assert_cmpstr (first.get_string_member ("model"), CompareOperator.EQ, "TV");
    assert_cmpstr (first.get_string_member ("ip"), CompareOperator.EQ, "127.0.0.22");
    assert_false (first.get_boolean_member ("manual"));
    yield Support.fake ("RemoveService", new Variant ("(s)", "plain"));
    yield Support.until (() => !cast.devices_json ().contains ("cast-plain"), "gone");
    // A service that cannot be resolved adds nothing
    yield Support.fake ("AddService", new Variant ("(ss)", "no-record", "127.0.0.23 1 0 fn=Gone id=g"));
    yield Support.until (() => cast.devices_json ().contains ("cast-g"), "found again");
    // What goes is named by the service, which neither the name nor the id in its record has to match
    yield Support.fake ("RemoveService", new Variant ("(s)", "no-record"));
    yield Support.until (() => !cast.devices_json ().contains ("cast-g"), "gone by its service name");

    // By hand
    try {
        cast.add_manual ("x", "nowhere");
        assert_not_reached ();
    } catch (DBusError.INVALID_ARGS e) {
    }

    cast.add_manual ("  ", "127.0.0.30");
    cast.add_manual (string.nfill (80, 'n'), "127.0.0.31");
    assert_true (cast.devices_json ().contains ("\"name\":\"127.0.0.30\""));
    assert_true (cast.devices_json ().contains ("\"name\":\"%s\"".printf (string.nfill (60, 'n'))));
    assert_true (settings.get_string ("cast-devices").contains ("127.0.0.31"));
    cast.remove_manual ("cast-127-0-0-31");
    cast.remove_manual ("cast-abc");
    assert_false (settings.get_string ("cast-devices").contains ("127.0.0.31"));
    assert_true (cast.devices_json ().contains ("cast-abc"));
    assert_cmpint (changes, CompareOperator.GT, 0);

    // How long to wait before a song changes is kept for each device, within two seconds
    assert_cmpfloat (cast.timing_for ("cast-abc"), CompareOperator.EQ, 0.0);
    cast.set_timing ("cast-abc", 9);
    assert_cmpfloat (cast.timing_for ("cast-abc"), CompareOperator.EQ, 2.0);
    cast.set_timing ("cast-abc", -1);
    assert_cmpfloat (cast.timing_for ("cast-abc"), CompareOperator.EQ, 0.0);
    try {
        cast.set_timing ("cast-none", 1);
        assert_not_reached ();
    } catch (DBusError.INVALID_ARGS e) {
    }

    settings.set_string ("cast-track-timing", "nonsense");
    assert_cmpfloat (cast.timing_for ("cast-abc"), CompareOperator.EQ, 0.0);
    cast.set_timing ("cast-abc", 1);
    assert_cmpfloat (cast.timing_for ("cast-abc"), CompareOperator.EQ, 1.0);
    cast.set_show_now_playing (false);
    assert_false (settings.get_boolean ("cast-show-now-playing"));
    cast.set_show_now_playing (true);

    foreach (var attempt in new string[] { "cast-none audio", "cast-abc smell", "cast-abc audio" }) {
        var words = attempt.split (" ");
        try {
            yield cast.start (words[0], words[1]);
            assert_not_reached ();
        } catch (DBusError.INVALID_ARGS e) {
            assert_true (words[0] == "cast-none" || words[1] == "smell");
        } catch (IOError.NOT_CONNECTED e) {
            assert_cmpstr (attempt, CompareOperator.EQ, "cast-abc audio");
        }
    }

    // Nothing answers: the reason is given and nothing is left behind
    cast.use_link (link);
    try {
        yield cast.start ("cast-127-0-0-20", "audio");
        assert_not_reached ();
    } catch (IOError.HOST_UNREACHABLE e) {
        assert_cmpstr (e.message, CompareOperator.EQ, "Could not reach Saved");
    }

    assert_cmpstr (field (cast, "error"), CompareOperator.EQ, "Could not reach Saved");
    assert_cmpstr (field (cast, "state"), CompareOperator.EQ, "");
    yield Support.until_sink (link, "oculus-cast.Saved", false);
    yield Support.until_default (link, "hw");
}

private async void audio_test () throws Error {
    var link = Support.link;
    var cast = yield make_cast (link);
    var device = new FakeCastDevice ();
    cast.start_discovery ();
    var id = yield discover (cast, device);

    var png = Support.test_path ("cover.png");
    FileUtils.set_data (png, { 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0, 0, 0, 13, 'I', 'H', 'D', 'R' });
    var text_file = Support.test_path ("secret.txt");
    FileUtils.set_contents (text_file, "not a picture");
    var png_url = File.new_for_path (png).get_uri ();

    yield Support.add_player ("tunes", "Tunes", "tunes");
    yield Support.player ("tunes", "Playing", "Song one", "Ann", "Record", png_url);

    yield cast.start (id, "audio");
    assert_cmpstr (field (cast, "state"), CompareOperator.EQ, "casting");
    assert_cmpstr (field (cast, "mode"), CompareOperator.EQ, "audio");
    assert_cmpstr (field (cast, "device"), CompareOperator.EQ, id);
    assert_cmpstr (field (cast, "name"), CompareOperator.EQ, "Living Room");
    assert_true (state (cast).get_boolean_member ("tracking"));
    assert_cmpstr (track_title (cast), CompareOperator.EQ, "Song one");
    yield Support.until_default (link, "oculus-cast.Living-Room");

    yield device.saw ("QUEUE_LOAD");
    assert_cmpint (device.count ("LAUNCH"), CompareOperator.EQ, 1);
    assert_cmpint (device.count ("CONNECT"), CompareOperator.EQ, 2);
    var media = queued (device, "QUEUE_LOAD");
    var url = media.get_string_member ("contentId");
    assert_true (url.has_prefix ("http://127.0.0.1:"));
    assert_true (url.has_suffix ("/seg/1.mp3"));
    assert_cmpstr (title_of (media), CompareOperator.EQ, "Song one");
    assert_cmpstr (media.get_string_member ("streamType"), CompareOperator.EQ, "BUFFERED");
    var web = url.replace ("/seg/1.mp3", "");
    assert_cmpstr (art_of (media), CompareOperator.EQ, web + "/art/1");
    assert_true (Support.read ("gst.log").contains ("device=oculus-cast.Living-Room.monitor"));

    // The device, and only it, can fetch the sound and the cover
    var got = yield fetch (url, 2000);
    assert_true (got.status == 200);
    assert_cmpstr (got.type, CompareOperator.EQ, "audio/mpeg");
    assert_cmpint (got.body[0], CompareOperator.EQ, 0xff);
    assert_cmpint (got.body[1], CompareOperator.EQ, 0xfb);
    assert_cmpint (got.body[626], CompareOperator.EQ, 0xff);
    got = yield fetch (web + "/art/1");
    assert_true (got.status == 200);
    assert_cmpstr (got.type, CompareOperator.EQ, "image/png");
    assert_cmpint (got.body.length, CompareOperator.EQ, 16);
    assert_true ((yield fetch (web + "/seg/99.mp3")).status == 404);
    assert_true ((yield fetch (web + "/seg/x.mp3")).status == 404);
    assert_true ((yield fetch (web + "/art/99")).status == 404);
    assert_true ((yield fetch (url, 0, "127.0.0.5")).status == 403);
    assert_true ((yield fetch (web + "/art/1", 0, "127.0.0.5")).status == 403);

    // It asks now and then, and is answered when it pings
    device.send (CastProtocol.HEARTBEAT, "{\"type\":\"PING\"}");
    yield device.saw ("PONG");
    yield device.saw ("GET_STATUS");

    device.status ("PLAYING", 1, 1);
    yield Support.until (() => field (cast, "player_state") == "PLAYING", "playing");

    // A new song is its own piece, added to the queue, and shown once the device gets there
    yield Support.player ("tunes", "Playing", "Song two", "Ann", "Record", "https://example.invalid/two.jpg");
    yield device.saw ("QUEUE_INSERT", 1, 20);
    assert_true (device.last ("QUEUE_INSERT").get_int_member ("mediaSessionId") == 7);
    media = queued (device, "QUEUE_INSERT");
    assert_cmpstr (title_of (media), CompareOperator.EQ, "Song two");
    assert_cmpstr (media.get_string_member ("contentId"), CompareOperator.EQ, web + "/seg/2.mp3");
    assert_cmpstr (art_of (media), CompareOperator.EQ, "https://example.invalid/two.jpg");
    assert_cmpstr (track_title (cast), CompareOperator.EQ, "Song one");
    device.send (CastProtocol.MEDIA, """{"type":"QUEUE_CHANGE","changeType":"INSERT","itemIds":[2]}""");
    device.status ("PLAYING", 2, 0);
    yield Support.until (() => track_title (cast) == "Song two", "shows the second song");

    // The first piece now ends where the second starts
    got = yield fetch (url);
    assert_true (got.status == 200);
    assert_true (got.body.length >= 8 * Stream.BYTES_PER_SECOND);
    assert_cmpint (got.body.length % 626, CompareOperator.EQ, 0);

    // A cover that is not a picture is not handed out
    cast.set_timing (id, 0.5);
    yield Support.player ("tunes", "Playing", "Song three", "", "", File.new_for_path (text_file).get_uri ());
    yield device.saw ("QUEUE_INSERT", 2, 20);
    media = queued (device, "QUEUE_INSERT");
    assert_cmpstr (title_of (media), CompareOperator.EQ, "Song three");
    assert_cmpstr (art_of (media), CompareOperator.EQ, web + "/art/3");
    assert_true ((yield fetch (web + "/art/3")).status == 404);
    assert_true ((yield fetch (web + "/art/2")).status == 404);

    // The queue ran out on the last piece
    device.send (CastProtocol.MEDIA, """{"type":"QUEUE_CHANGE","changeType":"INSERT","itemIds":[3]}""");
    device.status ("IDLE", 3, 0, "FINISHED");
    yield until_idle (cast, "Living Room stopped playing");
    yield device.saw ("STOP");
    assert_cmpstr (device.last ("STOP").get_string_member ("sessionId"), CompareOperator.EQ, "session-1");
    yield Support.until_default (link, "hw");
    yield Support.until_sink (link, "oculus-cast.Living-Room", false);

    // Refused to play, or something else took the device over; with titles off there is one fixed title
    cast.set_show_now_playing (false);
    yield cast.start (id, "audio");
    yield device.saw ("QUEUE_LOAD", 2);
    assert_cmpstr (title_of (queued (device, "QUEUE_LOAD")), CompareOperator.EQ, "Sound from this computer");
    assert_false (state (cast).get_boolean_member ("tracking"));
    assert_false (state (cast).has_member ("track"));
    device.status ("IDLE", 1, 0, "ERROR");
    yield until_idle (cast, "Living Room could not play the sound");

    yield cast.start (id, "audio");
    yield device.saw ("QUEUE_LOAD", 3);
    device.send (CastProtocol.MEDIA, "{\"type\":\"OTHER\"}");
    device.status ("PLAYING", 1, 1);
    device.status ("IDLE", 1, 1, "INTERRUPTED");
    yield until_idle (cast, "");
    cast.set_show_now_playing (true);

    // Stopped by the user, then by the device hanging up
    yield cast.start (id, "audio");
    var stops = device.count ("STOP");
    yield cast.stop ();
    yield device.saw ("STOP", stops + 1);
    assert_cmpstr (field (cast, "state"), CompareOperator.EQ, "");
    assert_cmpstr (field (cast, "error"), CompareOperator.EQ, "");
    yield cast.start (id, "audio");
    device.hang_up ();
    yield until_idle (cast, "");

    // The encoder giving up ends it
    FileUtils.set_contents (Support.test_path ("gst-fails"), "");
    try {
        yield cast.start (id, "audio");
    } catch (Error e) {
        assert_not_reached ();
    }

    yield until_idle (cast, "The sound stopped");
    FileUtils.remove (Support.test_path ("gst-fails"));

    // A device that stops moving has its queue started again with the song playing now
    var loads = device.count ("QUEUE_LOAD") + 1;
    yield cast.start (id, "audio");
    yield device.saw ("QUEUE_LOAD", loads);
    device.status ("BUFFERING", 1, 0);
    yield device.saw ("QUEUE_LOAD", loads + 1, 30);
    media = queued (device, "QUEUE_LOAD");
    assert_cmpstr (media.get_string_member ("streamType"), CompareOperator.EQ, "LIVE");
    assert_cmpstr (title_of (media), CompareOperator.EQ, "Song three");
    yield cast.stop ();
    device.stop ();
}

private async void screen_test () throws Error {
    var link = Support.link;
    var cast = yield make_cast (link);
    var device = new FakeCastDevice ();
    cast.start_discovery ();
    var id = yield discover (cast, device);

    // Saying no to the picker, the desktop failing, choosing nothing, and a desktop that never answers (which is
    // given half a minute)
    foreach (var mode in new string[] { "Start:1", "CreateSession:2", "Start:empty", "CreateSession:silent" }) {
        yield Support.fake ("SetPortal", new Variant ("(s)", mode));
        var expected = mode == "CreateSession:2" ? "The desktop would not share the screen" : "No screen was chosen";
        try {
            yield cast.start (id, "screen");
            assert_not_reached ();
        } catch (Error e) {
            if (e.message != expected) {
                error ("%s: %s", mode, e.message);
            }
        }

        assert_cmpstr (field (cast, "error"), CompareOperator.EQ, expected);
        assert_cmpstr (field (cast, "state"), CompareOperator.EQ, "");
        yield Support.until_default (link, "hw");
    }

    yield Support.fake ("SetPortal", new Variant ("(s)", "ok"));
    yield cast.start (id, "screen");
    assert_cmpstr (field (cast, "mode"), CompareOperator.EQ, "screen");
    assert_cmpstr (field (cast, "state"), CompareOperator.EQ, "casting");
    yield device.saw ("LOAD");
    var media = device.last ("LOAD").get_object_member ("media");
    var url = media.get_string_member ("contentId");
    assert_true (url.has_suffix ("/cast.webm"));
    assert_cmpstr (media.get_string_member ("contentType"), CompareOperator.EQ, "video/webm");
    var calls = yield Support.fake ("PortalCalls");
    assert_cmpstr (calls.get_child_value (0).get_string (), CompareOperator.EQ, "CreateSession SelectSources Start OpenPipeWireRemote ");

    assert_true ((yield fetch (url, 0, "127.0.0.5")).status == 403);
    // What the desktop gives for the screen reaches the device; when it ends, so does the cast
    var got = yield fetch (url);
    var body = got.body;
    body += 0;
    assert_true (got.status == 200);
    assert_cmpstr (got.type, CompareOperator.EQ, "video/webm");
    assert_cmpstr ((string) body, CompareOperator.EQ, "picture of the screen");
    assert_true (Support.read ("gst.log").contains ("path=42"));
    yield until_idle (cast, "");
    calls = yield Support.fake ("PortalCalls");
    assert_true (calls.get_child_value (0).get_string ().has_suffix ("Close "));

    // A device that never starts the player
    device.launches = false;
    try {
        yield cast.start (id, "audio");
        assert_not_reached ();
    } catch (IOError.TIMED_OUT e) {
        assert_cmpstr (e.message, CompareOperator.EQ, "Living Room did not start the player");
    }

    yield Support.until_default (link, "hw");
    device.stop ();
}

public void add_cast_tests () {
    unowned TestSuite cast_suite = Support.suite ("cast");
    Support.add (cast_suite, "devices", (done) => {
        devices_test.begin ((obj, res) => {
            try {
                devices_test.end (res);
            } catch (Error e) {
                error ("%s", e.message);
            }

            done ();
        });
    });
    Support.add (cast_suite, "audio", (done) => {
        audio_test.begin ((obj, res) => {
            try {
                audio_test.end (res);
            } catch (Error e) {
                error ("%s", e.message);
            }

            done ();
        });
    });
    unowned TestSuite screen_suite = Support.suite ("screen");
    Support.add (screen_suite, "cast", (done) => {
        screen_test.begin ((obj, res) => {
            try {
                screen_test.end (res);
            } catch (Error e) {
                error ("%s", e.message);
            }

            done ();
        });
    });
}
