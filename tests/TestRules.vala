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
    assert (ips.length == 2 && ips[0] == "100.64.0.2" && ips[1] == "fd7a:115c:a1e0::5");
    assert (Rules.allowed_peers ("nonsense").length == 0);
    assert (Rules.allowed_peers ("{}").length == 0);
    assert (Rules.is_ip ("100.64.0.2") && !Rules.is_ip ("") && !Rules.is_ip ("a b") && !Rules.is_ip ("100.64.0.2 x=1"));
}

private void test_tunnel () {
    string local;
    var args = Rules.tunnel_module ("source", "100.64.0.2", "My Desktop", "alsa_output.pci.stereo.monitor", "low",
                                    "Desktop: Speakers", out local);
    assert (local == "oculus-net.My-Desktop.alsa_output-pci-stereo-monitor");
    assert (args == "server=tcp:100.64.0.2:4713 source=alsa_output.pci.stereo.monitor source_name=" + local
                    + " latency_msec=40 source_properties='device.description=\"Desktop: Speakers\"'");
    assert (Rules.tunnel_module ("sink", "fd7a::1", "x", "out", "high", "d", out local).contains ("tcp:[fd7a::1]:4713"));

    // Nothing from the other computer can add an option or break out of the argument
    assert (Rules.tunnel_module ("source", "100.64.0.2", "x", "a latency_msec=1", "low", "d", out local) == null);
    assert (Rules.tunnel_module ("source", "100.64.0.2", "x", "a\"b", "low", "d", out local) == null);
    assert (Rules.tunnel_module ("source", "100.64.0.2", "x", "", "low", "d", out local) == null);
    assert (Rules.tunnel_module ("module", "100.64.0.2", "x", "a", "low", "d", out local) == null);
    assert (Rules.tunnel_module ("source", "1.1.1.1 server=x", "x", "a", "low", "d", out local) == null);
    var shown = Rules.tunnel_module ("source", "100.64.0.2", "x", "a", "low", "Say \"hi\" 'there'", out local);
    assert (!shown.contains ("Say \"hi\""));
    assert (Rules.latency_ms ("nonsense") == 100 && Rules.latency_ms ("high") == 300);
}

private void test_chains () {
    assert (Chains.is_safe_name ("alsa_output.pci-0000_02_00.1.hdmi-stereo") && Chains.is_safe_name ("bluez_output.AA_BB.1"));
    assert (!Chains.is_safe_name ("") && !Chains.is_safe_name ("a b") && !Chains.is_safe_name ("a\"b") && !Chains.is_safe_name ("a}b"));
    assert (Chains.text_value ("My \"quote\" \\ ok") == "My quote  ok");

    // The equalizer: ten bands on each side, linked in a row, and the compressor only when asked for and present
    var conf = Chains.output_chain ("alsa_out", "oculus-eq.alsa_out", "Enhanced", Chains.preset_gains ("bass"), false, 50, true);
    assert (conf != null && conf.contains ("target.object = \"alsa_out\"") && conf.contains ("name = eqL9") && conf.contains ("name = eqR0"));
    assert (conf.contains ("Gain = 6.0") && !conf.contains ("sc4m"));
    var night = Chains.output_chain ("alsa_out", "oculus-eq.alsa_out", "Enhanced", Chains.preset_gains ("flat"), true, 100, true);
    assert (night.contains ("plugin = sc4m_1916") && night.contains ("\"Ratio (1:n)\" = 10.0"));
    assert (!Chains.output_chain ("alsa_out", "x", "d", Chains.preset_gains ("flat"), true, 50, false).contains ("sc4m"));
    assert (Chains.output_chain ("bad name", "x", "d", {}, false, 50, true) == null);
    assert (Chains.output_chain ("out\" } evil", "x", "d", {}, false, 50, true) == null);

    // Gains stay within what the filters take, and a list of the wrong length is flat
    var clean = Chains.clean_gains ({ 99, -99, 1, 2, 3, 4, 5, 6, 7, double.NAN });
    assert (clean[0] == 12 && clean[1] == -12 && clean[9] == 0);
    assert (Chains.is_flat (Chains.clean_gains ({ 1, 2 })));

    var mic = Chains.microphone_chain ("alsa_input.usb", "oculus-mic.alsa_input.usb", "Clean \"mic\"");
    assert (mic != null && mic.contains ("libspa-aec-webrtc") && mic.contains ("target.object = \"alsa_input.usb\"")
            && !mic.contains ("\"mic\""));
    assert (Chains.microphone_chain ("in put", "x", "d") == null);

    assert (Chains.combined_sink ({ "a" }, "oculus-combined", "x") == null);
    assert (Chains.combined_sink ({ "a", "b,c" }, "oculus-combined", "x") == null);
    assert (Chains.combined_sink ({ "a", "b" }, "oculus-combined", "All") == "sink_name=oculus-combined slaves=a,b sink_properties=device.description=\"All\"");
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
    assert (states.length == 5 && states[0] && states[1] && states[2] && !states[3] && !states[4]);
    states = Chains.rule_states (rules, { "speakers" }, { "analog-output-speaker" }, "Cafe");
    assert (!states[0] && !states[1] && !states[2]);
}

private void test_cast_protocol () {
    // A message goes out with its length first and reads back the same
    var bytes = CastProtocol.encode ("sender-0", "receiver-0", CastProtocol.CONNECTION, CastProtocol.connect_payload ());
    var length = ((int) bytes[0] << 24) | ((int) bytes[1] << 16) | ((int) bytes[2] << 8) | bytes[3];
    assert (length == bytes.length - 4);
    var message = CastProtocol.decode (bytes[4:bytes.length]);
    assert (message != null && message.source == "sender-0" && message.destination == "receiver-0");
    assert (message.name_space == CastProtocol.CONNECTION && message.payload == "{\"type\":\"CONNECT\"}");

    // A payload longer than 127 bytes needs a two-byte length
    var long_payload = string.nfill (300, 'x');
    var big = CastProtocol.encode ("a", "b", "c", long_payload);
    var back = CastProtocol.decode (big[4:big.length]);
    assert (back != null && back.payload == long_payload);

    // Bytes that are not a message are refused, and so are lengths that run past the end
    assert (CastProtocol.decode ({ 0x12, 0x40, 0x01 }) == null);
    assert (CastProtocol.decode ({ 0x0f }) == null);

    // The player the device started is found in its status
    string session, transport;
    var status = "{\"type\":\"RECEIVER_STATUS\",\"status\":{\"applications\":[{\"appId\":\"CC1AD845\",\"sessionId\":\"s-1\",\"transportId\":\"t-1\"}]}}";
    assert (CastProtocol.app_from_status (status, out session, out transport) && session == "s-1" && transport == "t-1");
    assert (!CastProtocol.app_from_status ("{\"type\":\"RECEIVER_STATUS\",\"status\":{}}", out session, out transport));
    assert (!CastProtocol.app_from_status ("not json", out session, out transport));

    // Text going into a message is quoted, so a title cannot break out of it
    var load = CastProtocol.load_payload ("s", "http://10.0.0.1:1/x", "audio/mpeg", "a\"b", 7);
    try {
        var parsed = Json.from_string (load).get_object ();
        assert (parsed.get_object_member ("media").get_object_member ("metadata").get_string_member ("title") == "a\"b");
        assert (parsed.get_object_member ("media").get_string_member ("streamType") == "LIVE");
    } catch (Error e) {
        error ("%s", e.message);
    }

    assert (CastProtocol.text_value ({ "id=abc", "fn=Living Room" }, "fn") == "Living Room");
    assert (CastProtocol.text_value ({ "id=abc" }, "fn") == null);
}

public int main (string[] args) {
    Test.init (ref args);
    Test.add_func ("/allowed", test_allowed);
    Test.add_func ("/tunnel", test_tunnel);
    Test.add_func ("/chains", test_chains);
    Test.add_func ("/cast", test_cast_protocol);
    Test.add_func ("/rules", test_rules_state);
    return Test.run ();
}
