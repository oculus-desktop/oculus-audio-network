/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

// Never released: down() waits for every holder of the shared connections to let go. GTestDBus's watcher ends the
// daemon when this process does.
private TestDBus private_bus;

/* Waits for the fake services to be on the bus */
private void wait_for_fakes () {
    var loop = new MainLoop ();
    var watch = Bus.watch_name (BusType.SESSION, "com.oculusdesktop.TestFakes", BusNameWatcherFlags.NONE,
                                () => loop.quit ());
    var timeout = Timeout.add_seconds (10, () => {
        error ("The fake services never came up");
    });
    loop.run ();
    Source.remove (timeout);
    Bus.unwatch_name (watch);
}

/* Run by with-sound.sh, one area at a time (-p): everything here talks to private buses and a private sound server */
public int main (string[] args) {
    Test.init (ref args);

    // One private bus stands in for the session and the system bus. GTestDBus clears the runtime folder, which the
    // sound server's clients need.
    var runtime = Environment.get_variable ("XDG_RUNTIME_DIR");
    private_bus = new TestDBus (TestDBusFlags.NONE);
    private_bus.up ();
    Environment.set_variable ("XDG_RUNTIME_DIR", runtime, true);
    Environment.set_variable ("DBUS_SYSTEM_BUS_ADDRESS", private_bus.get_bus_address (), true);

    Subprocess fakes;
    try {
        fakes = new Subprocess (SubprocessFlags.NONE, Environment.get_variable ("FAKES"));
    } catch (Error e) {
        error ("%s", e.message);
    }

    wait_for_fakes ();
    add_link_tests ();
    add_service_tests ();
    add_enhance_tests ();
    add_mpris_tests ();
    add_cast_tests ();
    var status = Test.run ();

    fakes.force_exit ();
    return status;
}
