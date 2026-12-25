/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

/* A connection to a PulseAudio-protocol server: this computer's own (PipeWire), or another computer's over the tailnet */
public class AudioNetwork.Link : Object {
    public class Device : Object {
        public string name;
        public string description;
        /* "sink": an output to play to. "source": something to listen to (an input, or what an output plays). */
        public string kind;
        public bool monitor;
    }

    public class App : Object {
        public uint32 index;
        public string name;
    }

    public class Sink : Object {
        public string name;
        public string description;
        /* The name of the port that is in use, such as "analog-output-headphones"; "" if it has none */
        public string port = "";
    }

    /* Outputs came, went or changed (or the default did) */
    public signal void sinks_changed ();
    /* The server went away, as when it restarts: this link is of no more use */
    public signal void lost ();

    private PulseAudio.GLibMainLoop loop = new PulseAudio.GLibMainLoop ();
    private PulseAudio.Context? context;
    private SourceFunc? waiting;
    private bool failed = false;
    private bool connected = false;
    /* Connected and not closed */
    public bool ready { get { return context != null && !failed && context.get_state () == PulseAudio.Context.State.READY; } }

    /* The context has to go before the main loop it uses, or PulseAudio aborts the program */
    ~Link () {
        close ();
    }

    /* @server: null for this computer's own, or "tcp:100.64.0.2:4713" */
    public async bool open (string? server) {
        var props = new PulseAudio.Proplist ();
        props.sets (PulseAudio.Proplist.PROP_APPLICATION_ID, "com.oculusdesktop.audionetwork");
        context = new PulseAudio.Context (loop.get_api (), null, props);
        context.set_state_callback ((c) => {
            var state = c.get_state ();
            if (state == PulseAudio.Context.State.READY || state == PulseAudio.Context.State.FAILED
                || state == PulseAudio.Context.State.TERMINATED) {
                failed = state != PulseAudio.Context.State.READY;
                if (!failed) {
                    connected = true;
                } else if (connected) {
                    connected = false;
                    Idle.add (() => {
                        lost ();
                        return Source.REMOVE;
                    });
                }

                if (waiting != null) {
                    var resume = (owned) waiting;
                    waiting = null;
                    Idle.add ((owned) resume);
                }
            }
        });

        if (context.connect (server, PulseAudio.Context.Flags.NOFAIL, null) < 0) {
            return false;
        }

        waiting = open.callback;
        // A computer that is off or unreachable would otherwise keep us waiting for a long time
        uint timeout = 0;
        timeout = Timeout.add_seconds (6, () => {
            timeout = 0;
            failed = true;
            if (waiting != null) {
                var resume = (owned) waiting;
                waiting = null;
                resume ();
            }

            return Source.REMOVE;
        });
        yield;
        if (timeout != 0) {
            Source.remove (timeout);
        }

        return !failed;
    }

    public void close () {
        if (context != null) {
            context.set_state_callback (null);
            context.disconnect ();
            context = null;
        }
    }

    public async GenericArray<Device> list_devices () {
        var found = new GenericArray<Device> ();
        if (context == null) {
            return found;
        }

        int pending = 2;
        SourceFunc resume = list_devices.callback;
        context.get_sink_info_list ((c, info, eol) => {
            if (eol > 0) {
                if (--pending == 0) {
                    Idle.add ((owned) resume);
                }

                return;
            }

            if (info != null) {
                var device = new Device ();
                device.name = info.name;
                device.description = info.description ?? info.name;
                device.kind = "sink";
                found.add (device);
            }
        });
        context.get_source_info_list ((c, info, eol) => {
            if (eol > 0) {
                if (--pending == 0) {
                    Idle.add ((owned) resume);
                }

                return;
            }

            if (info != null) {
                var device = new Device ();
                device.name = info.name;
                device.description = info.description ?? info.name;
                device.kind = "source";
                device.monitor = info.monitor_of_sink != PulseAudio.INVALID_INDEX;
                found.add (device);
            }
        });
        yield;
        return found;
    }

    /* The index of the module, or uint32.MAX if it could not be loaded */
    public async uint32 load_module (string name, string arguments) {
        uint32 result = uint32.MAX;
        if (context == null) {
            return result;
        }

        SourceFunc resume = load_module.callback;
        context.load_module (name, arguments, (c, index) => {
            result = index;
            Idle.add ((owned) resume);
        });
        yield;
        return result;
    }

    public async bool unload_module (uint32 index) {
        bool done = false;
        if (context == null) {
            return false;
        }

        SourceFunc resume = unload_module.callback;
        context.unload_module (index, (c, success) => {
            done = success > 0;
            Idle.add ((owned) resume);
        });
        yield;
        return done;
    }

    /* Starts telling us when outputs change */
    public void watch_outputs () {
        if (context == null) {
            return;
        }

        context.set_subscribe_callback ((c, type, index) => sinks_changed ());
        context.subscribe (PulseAudio.Context.SubscriptionMask.SINK | PulseAudio.Context.SubscriptionMask.SERVER);
    }

    /* The programs playing sound, as the sound system sees them */
    public async GenericArray<App> list_apps () {
        var found = new GenericArray<App> ();
        if (context == null) {
            return found;
        }

        SourceFunc resume = list_apps.callback;
        context.get_sink_input_info_list ((c, info, eol) => {
            if (eol > 0) {
                Idle.add ((owned) resume);
                return;
            }

            if (info != null) {
                var app = new App ();
                app.index = info.index;
                app.name = info.proplist.gets ("application.name") ?? info.name ?? "";
                found.add (app);
            }
        });
        yield;
        return found;
    }

    /* What is known of each program playing to the output called @sink_name, to tell which music player is behind it */
    public async GenericArray<Mpris.Hint> hints_on_sink (string sink_name) {
        var found = new GenericArray<Mpris.Hint> ();
        if (context == null) {
            return found;
        }

        uint32 sink_index = uint32.MAX;
        SourceFunc resume_sink = hints_on_sink.callback;
        context.get_sink_info_by_name (sink_name, (c, info, eol) => {
            // Below zero: there is no such output, and nothing more will be said
            if (eol != 0) {
                Idle.add ((owned) resume_sink);
                return;
            }

            if (info != null) {
                sink_index = info.index;
            }
        });
        yield;
        if (sink_index == uint32.MAX) {
            return found;
        }

        SourceFunc resume = hints_on_sink.callback;
        context.get_sink_input_info_list ((c, info, eol) => {
            if (eol > 0) {
                Idle.add ((owned) resume);
                return;
            }

            if (info != null && info.sink == sink_index) {
                var hint = new Mpris.Hint ();
                hint.name = info.proplist.gets ("application.name") ?? "";
                hint.binary = info.proplist.gets ("application.process.binary") ?? "";
                hint.app_id = info.proplist.gets ("application.id") ?? info.proplist.gets ("pipewire.access.portal.app_id") ?? "";
                hint.pid = (uint) uint64.parse (info.proplist.gets ("application.process.id") ?? "0");
                found.add (hint);
            }
        });
        yield;
        return found;
    }

    public async bool move_app (uint32 index, string sink_name) {
        bool done = false;
        if (context == null) {
            return false;
        }

        SourceFunc resume = move_app.callback;
        context.move_sink_input_by_name (index, sink_name, (c, success) => {
            done = success > 0;
            Idle.add ((owned) resume);
        });
        yield;
        return done;
    }

    public async string default_sink () {
        string name = "";
        if (context == null) {
            return name;
        }

        SourceFunc resume = default_sink.callback;
        context.get_server_info ((c, info) => {
            name = info != null ? (info.default_sink_name ?? "") : "";
            Idle.add ((owned) resume);
        });
        yield;
        return name;
    }

    public async bool set_default_sink (string name) {
        bool done = false;
        if (context == null) {
            return false;
        }

        SourceFunc resume = set_default_sink.callback;
        context.set_default_sink (name, (c, success) => {
            done = success > 0;
            Idle.add ((owned) resume);
        });
        yield;
        return done;
    }

    public async GenericArray<Sink> list_sinks () {
        var found = new GenericArray<Sink> ();
        if (context == null) {
            return found;
        }

        SourceFunc resume = list_sinks.callback;
        context.get_sink_info_list ((c, info, eol) => {
            if (eol > 0) {
                Idle.add ((owned) resume);
                return;
            }

            if (info != null) {
                var sink = new Sink ();
                sink.name = info.name;
                sink.description = info.description ?? info.name;
                if (info.active_port != null) {
                    sink.port = ((PulseAudio.SinkPortInfo*) info.active_port)->name ?? "";
                }

                found.add (sink);
            }
        });
        yield;
        return found;
    }
}
