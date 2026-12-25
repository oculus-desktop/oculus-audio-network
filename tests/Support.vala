/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

using AudioNetwork;

namespace Support {
    public async void sleep (uint ms) {
        Timeout.add (ms, () => {
            sleep.callback ();
            return Source.REMOVE;
        });
        yield;
    }

    public delegate bool Condition ();

    /* Waits until @condition holds, and fails the test if it never does */
    public async void until (owned Condition condition, string what, uint seconds = 10) {
        var deadline = get_monotonic_time () + seconds * 1000000;
        while (!condition ()) {
            if (get_monotonic_time () > deadline) {
                error ("Never happened: %s", what);
            }

            yield sleep (30);
        }
    }

    public DBusConnection bus () {
        try {
            return Bus.get_sync (BusType.SESSION);
        } catch (Error e) {
            error ("%s", e.message);
        }
    }

    /* Steers the fake services */
    public async Variant fake (string method, Variant? arguments = null) {
        try {
            return yield bus ().call ("com.oculusdesktop.TestFakes", "/fakes", "com.oculusdesktop.TestFakes", method,
                                      arguments, null, DBusCallFlags.NONE, 5000);
        } catch (Error e) {
            error ("%s: %s", method, e.message);
        }
    }

    public async void player (string name, string status, string title, string artist = "", string album = "",
                              string art = "") {
        yield fake ("SetPlayer", new Variant ("(ssssss)", name, status, title, artist, album, art));
    }

    public async void add_player (string name, string identity = "", string desktop_entry = "") {
        yield fake ("AddPlayer", new Variant ("(sss)", name, identity, desktop_entry));
        var found = false;
        while (!found) {
            try {
                var reply = yield bus ().call ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                                               "NameHasOwner",
                                               new Variant ("(s)", "org.mpris.MediaPlayer2." + name), null,
                                               DBusCallFlags.NONE, 2000);
                reply.get ("(b)", out found);
            } catch (Error e) {
                error ("%s", e.message);
            }
        }
    }

    /* The sound server is up, with two outputs of our own, "hw" the default */
    public async Link sound () {
        var link = new Link ();
        for (int i = 0; ; i++) {
            if (yield link.open (null)) {
                break;
            }

            assert_cmpint (i, CompareOperator.LT, 50);
            link.close ();
            yield sleep (100);
        }

        if (!(yield has_sink (link, "hw"))) {
            assert_true ((yield link.load_module ("module-null-sink",
                                             "sink_name=hw sink_properties=device.description=\"Speakers\"")) != uint32.MAX);
            assert_true ((yield link.load_module ("module-null-sink", "sink_name=hw2")) != uint32.MAX);
        }

        // The session manager may still be coming up
        for (int i = 0; (yield link.default_sink ()) != "hw"; i++) {
            assert_cmpint (i, CompareOperator.LT, 200);
            yield link.set_default_sink ("hw");
            yield sleep (100);
        }

        return link;
    }

    public async bool has_sink (Link link, string name) {
        foreach (var sink in yield link.list_sinks ()) {
            if (sink.name == name) {
                return true;
            }
        }

        return false;
    }

    public async void until_sink (Link link, string name, bool there) {
        for (int i = 0; (yield has_sink (link, name)) != there; i++) {
            if (i > 200) {
                error ("Output %s never %s", name, there ? "appeared" : "went");
            }

            yield sleep (50);
        }
    }

    public async void until_default (Link link, string name) {
        for (int i = 0; (yield link.default_sink ()) != name; i++) {
            if (i > 200) {
                error ("Default output is %s, not %s", yield link.default_sink (), name);
            }

            yield sleep (50);
        }
    }

    public string test_path (string name) {
        return Path.build_filename (Environment.get_variable ("TEST_DIR"), name);
    }

    public string read (string name) {
        try {
            string text;
            FileUtils.get_contents (test_path (name), out text);
            return text;
        } catch (Error e) {
            return "";
        }
    }

    public Json.Node json (string text) {
        try {
            return Json.from_string (text);
        } catch (Error e) {
            error ("%s in %s", e.message, text);
        }
    }

    /* A main loop around a test that waits for things */
    public delegate void Done ();
    public delegate void Test (owned Done done);

    public void run (Test test) {
        var loop = new MainLoop ();
        var finished = false;
        test (() => {
            finished = true;
            loop.quit ();
        });
        if (!finished) {
            loop.run ();
        }
    }

    /* A test case with a GLib fixture: a connection to the sound server, opened before and closed after */
    public Link link;

    private class SoundCase {
        private Test body;

        public SoundCase (owned Test body) {
            this.body = (owned) body;
        }

        public void set_up (void* fixture) {
            run ((done) => {
                sound.begin ((obj, res) => {
                    link = sound.end (res);
                    done ();
                });
            });
        }

        public void run_body (void* fixture) {
            run ((done) => body ((owned) done));
        }

        public void tear_down (void* fixture) {
            // GLib also calls this when it frees a case, one that never ran included
            if (link != null) {
                link.close ();
                link = null;
            }
        }
    }

    // The suites keep only pointers to the cases' methods
    private GenericArray<SoundCase> cases;

    public void add (TestSuite suite, string name, owned Test body) {
        if (cases == null) {
            cases = new GenericArray<SoundCase> ();
        }

        var sound_case = new SoundCase ((owned) body);
        cases.add (sound_case);
        suite.add (new TestCase (name, sound_case.set_up, sound_case.run_body, sound_case.tear_down));
    }

    public unowned TestSuite suite (string name) {
        var created = new TestSuite (name);
        unowned TestSuite added = created;
        TestSuite.get_root ().add_suite ((owned) created);
        return added;
    }
}
