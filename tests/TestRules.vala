/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

using AudioNetwork;

private const string PEERS = """[
  {"name":"laptop","ip":"100.64.0.2","online":true,"owner":true},
  {"name":"asleep","ip":"100.64.0.3","online":false,"owner":true},
  {"name":"friend","ip":"100.64.0.4","online":true,"owner":false},
  {"name":"v6","ip":"fd7a:115c:a1e0::5","online":true,"owner":true},
  {"name":"evil","ip":"1.2.3.4;auth-anonymous=1","online":true,"owner":true}
]""";

private void test_allowed () {
    var ips = Rules.allowed_peers (PEERS);
    assert_cmpint (ips.length, CompareOperator.EQ, 2);
    assert_cmpstr (ips[0], CompareOperator.EQ, "100.64.0.2");
    assert_cmpstr (ips[1], CompareOperator.EQ, "fd7a:115c:a1e0::5");
    assert_cmpint (Rules.allowed_peers ("nonsense").length, CompareOperator.EQ, 0);
    assert_cmpint (Rules.allowed_peers ("{}").length, CompareOperator.EQ, 0);
    assert_true (Rules.is_ip ("100.64.0.2"));
    assert_false (Rules.is_ip (""));
    assert_false (Rules.is_ip ("a b"));
    assert_false (Rules.is_ip ("100.64.0.2 x=1"));
}

private void test_tunnel () {
    string local;
    var args = Rules.tunnel_module ("source", "100.64.0.2", "My Desktop", "alsa_output.pci.stereo.monitor", "low",
                                    "Desktop: Speakers", out local);
    assert_cmpstr (local, CompareOperator.EQ, "oculus-net.My-Desktop.alsa_output-pci-stereo-monitor");
    assert_cmpstr (args, CompareOperator.EQ, "server=tcp:100.64.0.2:4713 source=alsa_output.pci.stereo.monitor source_name=" + local
                    + " latency_msec=40 source_properties='device.description=\"Desktop: Speakers\"'");
    assert_true (Rules.tunnel_module ("sink", "fd7a::1", "x", "out", "high", "d", out local).contains ("tcp:[fd7a::1]:4713"));

    // Nothing from the other computer can add an option or break out of the argument
    assert_null (Rules.tunnel_module ("source", "100.64.0.2", "x", "a latency_msec=1", "low", "d", out local));
    assert_null (Rules.tunnel_module ("source", "100.64.0.2", "x", "a\"b", "low", "d", out local));
    assert_null (Rules.tunnel_module ("source", "100.64.0.2", "x", "", "low", "d", out local));
    assert_null (Rules.tunnel_module ("module", "100.64.0.2", "x", "a", "low", "d", out local));
    assert_null (Rules.tunnel_module ("source", "1.1.1.1 server=x", "x", "a", "low", "d", out local));
    var shown = Rules.tunnel_module ("source", "100.64.0.2", "x", "a", "low", "Say \"hi\" 'there'", out local);
    assert_false (shown.contains ("Say \"hi\""));
    assert_cmpint (Rules.latency_ms ("nonsense"), CompareOperator.EQ, 100);
    assert_cmpint (Rules.latency_ms ("high"), CompareOperator.EQ, 300);
}

private void test_chains () {
    assert_true (Chains.is_safe_name ("alsa_output.pci-0000_02_00.1.hdmi-stereo"));
    assert_true (Chains.is_safe_name ("bluez_output.AA_BB.1"));
    assert_false (Chains.is_safe_name (""));
    assert_false (Chains.is_safe_name ("a b"));
    assert_false (Chains.is_safe_name ("a\"b"));
    assert_false (Chains.is_safe_name ("a}b"));
    assert_cmpstr (Chains.text_value ("My \"quote\" \\ ok"), CompareOperator.EQ, "My quote  ok");

    // The equalizer: ten bands on each side, linked in a row, and the compressor only when asked for and present
    var conf = Chains.output_chain ("alsa_out", "oculus-eq.alsa_out", "Enhanced", Chains.preset_gains ("bass"), false, 50, true);
    assert_nonnull (conf);
    assert_true (conf.contains ("target.object = \"alsa_out\""));
    assert_true (conf.contains ("name = eqL9"));
    assert_true (conf.contains ("name = eqR0"));
    assert_true (conf.contains ("Gain = 6.0"));
    assert_false (conf.contains ("sc4m"));
    var night = Chains.output_chain ("alsa_out", "oculus-eq.alsa_out", "Enhanced", Chains.preset_gains ("flat"), true, 100, true);
    assert_true (night.contains ("plugin = sc4m_1916"));
    assert_true (night.contains ("\"Ratio (1:n)\" = 10.0"));
    assert_false (Chains.output_chain ("alsa_out", "x", "d", Chains.preset_gains ("flat"), true, 50, false).contains ("sc4m"));
    assert_null (Chains.output_chain ("bad name", "x", "d", {}, false, 50, true));
    assert_null (Chains.output_chain ("out\" } evil", "x", "d", {}, false, 50, true));

    // Gains stay within what the filters take, and a list of the wrong length is flat
    var clean = Chains.clean_gains ({ 99, -99, 1, 2, 3, 4, 5, 6, 7, double.NAN });
    assert_cmpfloat (clean[0], CompareOperator.EQ, 12);
    assert_cmpfloat (clean[1], CompareOperator.EQ, -12);
    assert_cmpfloat (clean[9], CompareOperator.EQ, 0);
    assert_true (Chains.is_flat (Chains.clean_gains ({ 1, 2 })));

    var mic = Chains.microphone_chain ("alsa_input.usb", "oculus-mic.alsa_input.usb", "Clean \"mic\"");
    assert_nonnull (mic);
    assert_true (mic.contains ("libspa-aec-webrtc"));
    assert_true (mic.contains ("target.object = \"alsa_input.usb\""));
    assert_false (mic.contains ("\"mic\""));
    assert_null (Chains.microphone_chain ("in put", "x", "d"));

    assert_null (Chains.combined_sink ({ "a" }, "oculus-combined", "x"));
    assert_null (Chains.combined_sink ({ "a", "b,c" }, "oculus-combined", "x"));
    assert_cmpstr (Chains.combined_sink ({ "a", "b" }, "oculus-combined", "All"), CompareOperator.EQ, "sink_name=oculus-combined slaves=a,b sink_properties=device.description=\"All\"");
}

private void test_rules_state () {
    Json.Array rules;
    try {
        rules = Json.from_string ("""[
          {"when":"port","text":"Headphones","sink":"speakers"},
          {"when":"device","text":"bluez","sink":"bluez_output.x"},
          {"when":"network","text":"Home","sink":"speakers"},
          {"when":"device","text":"hdmi","sink":"missing"},
          {"when":"port","text":"x","sink":"a b"}]""").get_array ();
    } catch (Error e) {
        error ("%s", e.message);
    }

    string[] names = { "speakers", "bluez_output.x" };
    var states = Chains.rule_states (rules, names, { "analog-output-headphones", "" }, "Home");
    assert_cmpint (states.length, CompareOperator.EQ, 5);
    assert_true (states[0]);
    assert_true (states[1]);
    assert_true (states[2]);
    assert_false (states[3]);
    assert_false (states[4]);
    states = Chains.rule_states (rules, { "speakers" }, { "analog-output-speaker" }, "Cafe");
    assert_false (states[0]);
    assert_false (states[1]);
    assert_false (states[2]);
}

private void test_cast_protocol () {
    // A message goes out with its length first and reads back the same
    var bytes = CastProtocol.encode ("sender-0", "receiver-0", CastProtocol.CONNECTION, CastProtocol.connect_payload ());
    var length = ((int) bytes[0] << 24) | ((int) bytes[1] << 16) | ((int) bytes[2] << 8) | bytes[3];
    assert_cmpint (length, CompareOperator.EQ, bytes.length - 4);
    var message = CastProtocol.decode (bytes[4:bytes.length]);
    assert_nonnull (message);
    assert_cmpstr (message.source, CompareOperator.EQ, "sender-0");
    assert_cmpstr (message.destination, CompareOperator.EQ, "receiver-0");
    assert_true (message.name_space == CastProtocol.CONNECTION);
    assert_cmpstr (message.payload, CompareOperator.EQ, "{\"type\":\"CONNECT\"}");

    // A payload longer than 127 bytes needs a two-byte length
    var long_payload = string.nfill (300, 'x');
    var big = CastProtocol.encode ("a", "b", "c", long_payload);
    var back = CastProtocol.decode (big[4:big.length]);
    assert_nonnull (back);
    assert_cmpstr (back.payload, CompareOperator.EQ, long_payload);

    // Bytes that are not a message are refused, and so are lengths that run past the end
    assert_null (CastProtocol.decode ({ 0x12, 0x40, 0x01 }));
    assert_null (CastProtocol.decode ({ 0x0f }));

    // The player the device started is found in its status
    string session, transport;
    var status = "{\"type\":\"RECEIVER_STATUS\",\"status\":{\"applications\":[{\"appId\":\"CC1AD845\",\"sessionId\":\"s-1\",\"transportId\":\"t-1\"}]}}";
    assert_true (CastProtocol.app_from_status (status, out session, out transport));
    assert_cmpstr (session, CompareOperator.EQ, "s-1");
    assert_cmpstr (transport, CompareOperator.EQ, "t-1");
    assert_false (CastProtocol.app_from_status ("{\"type\":\"RECEIVER_STATUS\",\"status\":{}}", out session, out transport));
    assert_false (CastProtocol.app_from_status ("not json", out session, out transport));

    // Text going into a message is quoted, so a title cannot break out of it
    var load = CastProtocol.load_payload ("s", "http://10.0.0.1:1/x", "audio/mpeg", "a\"b", 7);
    try {
        var parsed = Json.from_string (load).get_object ();
        assert_cmpstr (parsed.get_object_member ("media").get_object_member ("metadata").get_string_member ("title"), CompareOperator.EQ, "a\"b");
        assert_cmpstr (parsed.get_object_member ("media").get_string_member ("streamType"), CompareOperator.EQ, "LIVE");
    } catch (Error e) {
        error ("%s", e.message);
    }

    assert_cmpstr (CastProtocol.text_value ({ "id=abc", "fn=Living Room" }, "fn"), CompareOperator.EQ, "Living Room");
    assert_null (CastProtocol.text_value ({ "id=abc" }, "fn"));
}

/* A made-up MP3 frame (MPEG-1 layer 3, 192 kbit/s, 44.1 kHz): the header is real, the rest is filled with @fill */
private uint8[] fake_frame (bool padded, uint8 fill) {
    var length = padded ? 627 : 626;
    var frame = new uint8[length];
    for (int i = 0; i < length; i++) {
        frame[i] = fill;
    }

    frame[0] = 0xff;
    frame[1] = 0xfb;
    frame[2] = (uint8) (0xb0 | (padded ? 2 : 0));
    frame[3] = 0x44;
    return frame;
}

private void test_stream () {
    var stream = new Stream ();
    // Frames arriving in awkward pieces are still found whole
    var all = new ByteArray ();
    for (int i = 0; i < 40; i++) {
        all.append (fake_frame (i % 3 == 0, (uint8) i));
    }

    int64 expected = all.len;
    int cut_at = 0;
    while (cut_at < (int) all.len) {
        var piece = int.min (1000, (int) all.len - cut_at);
        stream.add (all.data[cut_at:cut_at + piece]);
        cut_at += piece;
        assert_true (stream.whole_end <= stream.total);
    }

    assert_true (stream.total == expected);
    assert_true (stream.whole_end == expected);

    // A cut lands on the start of a frame, and two pieces together are the whole, each byte once
    var cut = stream.cut_at_or_after (10000);
    var check = 0;
    int64 position = 0;
    for (int i = 0; i < 40; i++) {
        if (position >= 10000) {
            assert_true (cut == position);
            check = 1;
            break;
        }

        position += (i % 3 == 0) ? 627 : 626;
    }

    assert_cmpint (check, CompareOperator.EQ, 1);
    var first = stream.read (0, cut, 1 << 20);
    var second = stream.read (cut, -1, 1 << 20);
    assert_nonnull (first);
    assert_nonnull (second);
    assert_true (first.get_size () + second.get_size () == (size_t) expected);
    assert_cmpint (first.get_data ()[0], CompareOperator.EQ, 0xff);
    assert_cmpint (second.get_data ()[0], CompareOperator.EQ, 0xff);
    assert_cmpint (second.get_data ()[1], CompareOperator.EQ, 0xfb);

    // A cut asked for beyond the end is the end; one a second back is earlier by about a second
    assert_true (stream.cut_at_or_after (expected + 5) == stream.whole_end);
    var back = stream.cut_near (stream.whole_end, -1.0, 0);
    assert_true (back < stream.whole_end);
    assert_true (stream.whole_end - back >= Stream.BYTES_PER_SECOND - 700);
    assert_true (stream.whole_end - back <= Stream.BYTES_PER_SECOND + 700);
    // ...and never before the floor
    assert_true (stream.cut_near (stream.whole_end, -1.0, stream.whole_end - 100) >= stream.whole_end - 100);

    // A partial frame at the end is not a place to cut
    var partial = fake_frame (false, 9);
    stream.add (partial[0:300]);
    assert_true (stream.whole_end == expected);
    assert_true (stream.total == expected + 300);
    stream.add (partial[300:partial.length]);
    assert_true (stream.whole_end == expected + 626);

    // Junk before a frame is skipped, and what is old goes
    var rolling = new Stream ();
    rolling.add ({ 0x00, 0x01, 0x02 });
    rolling.add (fake_frame (false, 1));
    assert_true (rolling.whole_end == 3 + 626);
    for (int i = 0; i < 4000; i++) {
        rolling.add (fake_frame (false, 2));
    }

    assert_true (rolling.base_position > 0);
    assert_true (rolling.total - rolling.base_position <= Stream.KEEP + 700);
    // A position that has gone starts at the first byte kept
    assert_true (rolling.start_of (0) == rolling.base_position);
    assert_true (rolling.read (0, -1, 100).get_size () == 100);
}

private void test_cast_queue () {
    var item = CastProtocol.queue_item ("http://10.0.0.1:1/seg/1.mp3", "a\"b", "Artist", "Album", "http://10.0.0.1:1/art/1", 1);
    try {
        var load = Json.from_string (CastProtocol.queue_load_payload ("sess", item, 5)).get_object ();
        assert_cmpstr (load.get_string_member ("type"), CompareOperator.EQ, "QUEUE_LOAD");
        assert_cmpstr (load.get_string_member ("sessionId"), CompareOperator.EQ, "sess");
        var first = load.get_array_member ("items").get_object_element (0);
        var media = first.get_object_member ("media");
        assert_cmpstr (media.get_string_member ("contentId"), CompareOperator.EQ, "http://10.0.0.1:1/seg/1.mp3");
        var metadata = media.get_object_member ("metadata");
        assert_cmpstr (metadata.get_string_member ("title"), CompareOperator.EQ, "a\"b");
        assert_cmpstr (metadata.get_string_member ("artist"), CompareOperator.EQ, "Artist");
        assert_true (metadata.get_int_member ("metadataType") == 3);
        assert_cmpstr (metadata.get_array_member ("images").get_object_element (0).get_string_member ("url"), CompareOperator.EQ, "http://10.0.0.1:1/art/1");

        var bare = Json.from_string (CastProtocol.queue_insert_payload (
            7, CastProtocol.queue_item ("u", "T", "", "", "", 2), 6)).get_object ();
        assert_true (bare.get_int_member ("mediaSessionId") == 7);
        assert_false (bare.get_array_member ("items").get_object_element (0).get_object_member ("media")
                .get_object_member ("metadata").has_member ("images"));
    } catch (Error e) {
        error ("%s", e.message);
    }

    var status = CastProtocol.media_status_from (
        "{\"type\":\"MEDIA_STATUS\",\"status\":[{\"mediaSessionId\":1,\"playerState\":\"IDLE\",\"idleReason\":\"FINISHED\","
        + "\"currentItemId\":2,\"currentTime\":12.5}]}");
    assert_nonnull (status);
    assert_cmpstr (status.player_state, CompareOperator.EQ, "IDLE");
    assert_cmpstr (status.idle_reason, CompareOperator.EQ, "FINISHED");
    assert_cmpint (status.current_item, CompareOperator.EQ, 2);
    assert_cmpint (status.media_session, CompareOperator.EQ, 1);
    assert_true (status.current_time == 12.5);
    assert_null (CastProtocol.media_status_from ("{\"type\":\"MEDIA_STATUS\",\"status\":[]}"));
    assert_null (CastProtocol.media_status_from ("{\"type\":\"RECEIVER_STATUS\"}"));
    assert_null (CastProtocol.media_status_from ("nope"));

    var ids = CastProtocol.inserted_items ("{\"type\":\"QUEUE_CHANGE\",\"changeType\":\"INSERT\",\"itemIds\":[4,5]}");
    assert_cmpint (ids.length, CompareOperator.EQ, 2);
    assert_cmpint (ids[0], CompareOperator.EQ, 4);
    assert_cmpint (ids[1], CompareOperator.EQ, 5);
    assert_cmpint (CastProtocol.inserted_items ("{\"type\":\"QUEUE_CHANGE\",\"changeType\":\"REMOVE\",\"itemIds\":[4]}").length, CompareOperator.EQ, 0);
}

public int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/allowed", test_allowed);
    Test.add_func ("/tunnel", test_tunnel);
    Test.add_func ("/chains", test_chains);
    Test.add_func ("/cast", test_cast_protocol);
    Test.add_func ("/cast-queue", test_cast_queue);
    Test.add_func ("/stream", test_stream);
    Test.add_func ("/rules", test_rules_state);
    return Test.run ();
}
