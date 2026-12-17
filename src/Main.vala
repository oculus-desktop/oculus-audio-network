/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

public int main (string[] args) {
    var loop = new MainLoop ();
    int status = 0;
    AudioNetwork.Service? service = null;
    AudioNetwork.Enhance? enhance = null;
    Bus.own_name (BusType.SESSION, "com.oculusdesktop.AudioNetwork1", BusNameOwnerFlags.NONE,
        (connection) => {
            service = new AudioNetwork.Service (connection);
            try {
                connection.register_object ("/com/oculusdesktop/AudioNetwork1", service);
            } catch (Error e) {
                critical ("Registering: %s", e.message);
                status = 1;
                loop.quit ();
                return;
            }

            enhance = new AudioNetwork.Enhance (connection);
            try {
                connection.register_object ("/com/oculusdesktop/AudioEnhance1", enhance);
            } catch (Error e) {
                warning ("Registering the audio enhancements: %s", e.message);
            }

            service.start.begin ();
            enhance.start.begin ();
        },
        null,
        () => {
            critical ("Could not get the name com.oculusdesktop.AudioNetwork1");
            status = 1;
            loop.quit ();
        });

    foreach (var signum in new int[] { Posix.Signal.INT, Posix.Signal.TERM }) {
        Unix.signal_add (signum, () => {
            loop.quit ();
            return Source.REMOVE;
        });
    }

    loop.run ();
    if (enhance != null) {
        enhance.stop ();
    }

    return status;
}
