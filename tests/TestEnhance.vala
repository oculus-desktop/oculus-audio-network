/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

using AudioNetwork;

/* com.oculusdesktop.AudioEnhance1 */

private int chains_started () {
    return int.max (0, Support.read ("pipewire-chains.log").split ("\n").length - 1);
}

private int last_chain_pid () {
    var lines = Support.read ("pipewire-chains.log").split ("\n");
    return int.parse (lines[lines.length - 2].split (" ")[0]);
}

private string chain_conf (int pid) {
    return Support.read ("chain.%d.conf".printf (pid));
}

/* The service starts them; they note themselves a moment later */
private async void started (int count, uint seconds = 10) {
    yield Support.until (() => chains_started () >= count, "chain %d started".printf (count), seconds);
    assert_cmpint (chains_started (), CompareOperator.EQ, count);
}

private async void enhance_test () throws Error {
    var link = Support.link;
    var settings = new Settings ("com.oculusdesktop.audioenhance");
    var enhance = new Enhance (Support.bus ());
    var announced = new HashTable<string, Variant> (str_hash, str_equal);
    Support.bus ().signal_subscribe (null, "org.freedesktop.DBus.Properties", "PropertiesChanged",
                                     "/com/oculusdesktop/AudioEnhance1", null, DBusSignalFlags.NONE,
                                     (c, s, p, i, n, parameters) => {
        var iter = parameters.get_child_value (1).iterator ();
        string key;
        Variant value;
        while (iter.next ("{sv}", out key, out value)) {
            announced[key] = value;
        }
    });

    assert_true (enhance.api_version == 1);
    yield enhance.start ();

    // What this computer can do depends on what is installed
    assert_true (Support.json (enhance.capabilities).get_object ().get_boolean_member ("compressor") == FileUtils.test ("/usr/lib/ladspa/sc4m_1916.so", FileTest.EXISTS));
    FileUtils.set_contents (Support.test_path ("ladspa/sc4m_1916.so"), "");
    assert_true (Support.json (enhance.capabilities).get_object ().get_boolean_member ("compressor"));
    FileUtils.remove (Support.test_path ("ladspa/sc4m_1916.so"));

    var outputs = yield enhance.list_outputs ();
    assert_true (outputs.contains ("{\"name\":\"hw\",\"description\":\"Speakers\",\"port\":\"\"}"));
    // Only real inputs: not what an output plays, and there are no microphones here
    assert_cmpstr ((yield enhance.list_inputs ()), CompareOperator.EQ, "[]");

    // Bad input is turned away and nothing is saved
    foreach (var bad in new string[] { "bad name", "a\"b", "" }) {
        try {
            yield enhance.set_output_effects (bad, "{}");
            assert_not_reached ();
        } catch (DBusError.INVALID_ARGS e) {
        }
    }

    foreach (var bad in new string[] { "nonsense", "[]" }) {
        try {
            yield enhance.set_output_effects ("hw", bad);
            assert_not_reached ();
        } catch (DBusError.INVALID_ARGS e) {
        }
    }

    assert_cmpstr (enhance.output_effects, CompareOperator.EQ, "{}");
    assert_cmpint (chains_started (), CompareOperator.EQ, 0);

    // An equalizer: a new output that plays on the real one, and becomes the default
    yield enhance.set_output_effects ("hw", """{"preset":"bass","strength":400}""");
    var saved = Support.json (enhance.output_effects).get_object ().get_object_member ("hw");
    assert_cmpstr (saved.get_string_member ("preset"), CompareOperator.EQ, "bass");
    assert_true (saved.get_int_member ("strength") == 100);
    assert_cmpfloat (saved.get_array_member ("gains").get_double_element (0), CompareOperator.EQ, 6.0);
    yield started (1);
    var pid = last_chain_pid ();
    assert_true (chain_conf (pid).contains ("target.object = \"hw\""));
    assert_true (chain_conf (pid).contains ("Gain = 6.0"));
    yield Support.until_sink (link, "oculus-eq.hw", true);
    yield Support.until_default (link, "oculus-eq.hw");
    assert_false ((yield enhance.list_outputs ()).contains ("oculus-eq."));
    yield Support.until (() => announced["OutputEffects"] != null, "announced");

    // The same again changes nothing
    yield enhance.set_output_effects ("hw", """{"preset":"bass","strength":400}""");
    yield Support.sleep (500);
    assert_cmpint (chains_started (), CompareOperator.EQ, 1);

    // If it dies it is brought back
    Posix.kill (pid, Posix.Signal.KILL);
    yield started (2, 15);
    yield Support.until_sink (link, "oculus-eq.hw", true);

    // Changed: restarted with the new gains. A list of the wrong length is flat, night mode keeps it on.
    yield enhance.set_output_effects ("hw", """{"preset":"custom","gains":[99,0,0,0,0,0,0,0,0,-3]}""");
    saved = Support.json (enhance.output_effects).get_object ().get_object_member ("hw");
    assert_cmpfloat (saved.get_array_member ("gains").get_double_element (0), CompareOperator.EQ, 12.0);
    yield started (3);
    assert_true (chain_conf (last_chain_pid ()).contains ("Gain = -3.0"));
    yield enhance.set_output_effects ("hw", """{"preset":"custom","gains":[1,2],"night":true}""");
    saved = Support.json (enhance.output_effects).get_object ().get_object_member ("hw");
    assert_true (saved.get_boolean_member ("night"));
    assert_cmpfloat (saved.get_array_member ("gains").get_double_element (1), CompareOperator.EQ, 0.0);
    yield started (4);

    // Flat with night off takes it away and gives the default back
    yield enhance.set_output_effects ("hw", """{"preset":"no such preset"}""");
    assert_cmpstr (enhance.output_effects, CompareOperator.EQ, "{}");
    yield Support.until_sink (link, "oculus-eq.hw", false);
    yield Support.until_default (link, "hw");

    // A cleaned-up microphone
    try {
        yield enhance.set_mic_cleanup ("no good");
        assert_not_reached ();
    } catch (DBusError.INVALID_ARGS e) {
    }

    var before = chains_started ();
    yield enhance.set_mic_cleanup ("hw.monitor");
    assert_cmpstr (enhance.mic_cleanup, CompareOperator.EQ, "hw.monitor");
    yield started (before + 1);
    assert_true (chain_conf (last_chain_pid ()).contains ("target.object = \"hw.monitor\""));
    var mic = last_chain_pid ();
    yield enhance.set_mic_cleanup ("");
    yield Support.until (() => Posix.kill (mic, 0) != 0, "microphone chain stopped");

    // Outputs played as one
    try {
        yield enhance.set_combined_outputs ({ "hw", "bad name" });
        assert_not_reached ();
    } catch (DBusError.INVALID_ARGS e) {
    }

    yield enhance.set_combined_outputs ({ "hw", "hw2" });
    assert_cmpint (enhance.combined_outputs.length, CompareOperator.EQ, 2);
    yield Support.until_sink (link, "oculus-combined", true);
    assert_false ((yield enhance.list_outputs ()).contains ("oculus-combined"));
    yield enhance.set_combined_outputs ({ "hw2", "hw" });
    yield Support.until_sink (link, "oculus-combined", true);
    yield enhance.set_combined_outputs ({ "hw" });
    assert_cmpint (enhance.combined_outputs.length, CompareOperator.EQ, 0);
    yield Support.until_sink (link, "oculus-combined", false);

    // Rules switch the output while they hold, and give it back
    foreach (var bad in new string[] { "nonsense", "{}" }) {
        try {
            yield enhance.set_output_rules (bad);
            assert_not_reached ();
        } catch (DBusError.INVALID_ARGS e) {
        }
    }

    yield enhance.set_output_rules ("""[{"when":"network","text":"Office","sink":"hw2"}, 7]""");
    assert_true (enhance.output_rules.contains ("Office"));
    assert_cmpstr ((yield link.default_sink ()), CompareOperator.EQ, "hw");
    yield Support.fake ("SetNetwork", new Variant ("(s)", "office"));
    yield Support.until_default (link, "hw2");
    yield Support.fake ("SetNetwork", new Variant ("(s)", ""));
    yield Support.until_default (link, "hw");

    // A device appearing
    yield enhance.set_output_rules ("""[{"when":"device","text":"dock","sink":"dock"}]""");
    var module = yield link.load_module ("module-null-sink", "sink_name=dock");
    yield Support.until_default (link, "dock");
    yield link.unload_module (module);
    yield Support.until_sink (link, "dock", false);

    enhance.stop ();
    assert_true (settings.get_string ("output-rules").contains ("dock"));
}

public void add_enhance_tests () {
    unowned TestSuite enhance_suite = Support.suite ("enhance");
    Support.add (enhance_suite, "all", (done) => {
        enhance_test.begin ((obj, res) => {
            try {
                enhance_test.end (res);
            } catch (Error e) {
                error ("%s", e.message);
            }

            done ();
        });
    });
}
