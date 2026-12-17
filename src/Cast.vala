/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

/* Plays this computer's sound, and with it the screen if asked, on a Chromecast or a TV with Chromecast built in. The
 * device is told a web address; it fetches the sound or picture from this computer and nothing leaves the local
 * network. It keeps a few seconds of delay, which is fine for music and for video as long as sound and picture go
 * together, so the picture is sent in the same stream as the sound. */
public class AudioNetwork.Cast : Object {
    private const string OUTPUT_PREFIX = "oculus-cast.";
    private const int SECONDS_TO_ANSWER = 15;

    public class Device {
        public string id;
        public string name;
        public string model = "";
        public string ip;
        public uint16 port = 8009;
        /* Added by hand rather than found on the network */
        public bool manual = false;
    }

    private class Channel : Object {
        public signal void received (CastProtocol.Message message);
        public signal void closed ();

        private TlsClientConnection tls;
        private SocketConnection socket;
        public string local_address = "";
        private bool open = false;
        private uint heartbeat = 0;
        private Queue<Bytes> outgoing = new Queue<Bytes> ();
        private bool writing = false;

        public async bool connect_to (string ip, uint16 port) {
            try {
                var client = new SocketClient () {
                    timeout = 8
                };
                socket = yield client.connect_to_host_async (ip, port, null);
                local_address = ((InetSocketAddress) socket.get_local_address ()).address.to_string ();
                tls = (TlsClientConnection) TlsClientConnection.@new (socket, null);
                // A Chromecast signs itself; it is trusted here only for being the one found on the local network
                tls.accept_certificate.connect (() => true);
                yield tls.handshake_async (Priority.DEFAULT, null);
                open = true;
                read_loop.begin ();
                heartbeat = Timeout.add_seconds (5, () => {
                    send ("sender-0", "receiver-0", CastProtocol.HEARTBEAT, CastProtocol.ping_payload (false));
                    return open;
                });
                return true;
            } catch (Error e) {
                debug ("Connecting to the device: %s", e.message);
                return false;
            }
        }

        public void send (string source, string destination, string name_space, string payload) {
            if (!open) {
                return;
            }

            outgoing.push_tail (new Bytes (CastProtocol.encode (source, destination, name_space, payload)));
            if (!writing) {
                flush.begin ();
            }
        }

        /* One write at a time: a stream takes no second one while the first is going */
        private async void flush () {
            writing = true;
            while (open && !outgoing.is_empty ()) {
                var next = outgoing.pop_head ();
                try {
                    size_t written;
                    yield tls.output_stream.write_all_async (next.get_data (), Priority.DEFAULT, null, out written);
                } catch (Error e) {
                    debug ("Writing to the device: %s", e.message);
                    writing = false;
                    close ();
                    return;
                }
            }

            writing = false;
        }

        private async void read_loop () {
            var input = tls.input_stream;
            try {
                while (open) {
                    var head = new uint8[4];
                    size_t got;
                    yield input.read_all_async (head, Priority.DEFAULT, null, out got);
                    if (got < 4) {
                        break;
                    }

                    var length = ((uint) head[0] << 24) | ((uint) head[1] << 16) | ((uint) head[2] << 8) | head[3];
                    if (length == 0 || length > CastProtocol.MAX_MESSAGE) {
                        break;
                    }

                    var body = new uint8[length];
                    yield input.read_all_async (body, Priority.DEFAULT, null, out got);
                    if (got < length) {
                        break;
                    }

                    var message = CastProtocol.decode (body);
                    if (message != null) {
                        if (message.name_space == CastProtocol.HEARTBEAT
                            && CastProtocol.message_type (message.payload) == "PING") {
                            send ("sender-0", "receiver-0", CastProtocol.HEARTBEAT, CastProtocol.ping_payload (true));
                        }

                        received (message);
                    }
                }
            } catch (Error e) {
                debug ("Reading from the device: %s", e.message);
            }

            close ();
        }

        public void close () {
            if (!open) {
                return;
            }

            open = false;
            if (heartbeat != 0) {
                Source.remove (heartbeat);
                heartbeat = 0;
            }

            try {
                socket.close ();
            } catch (Error e) {
                debug ("Closing: %s", e.message);
            }

            closed ();
        }
    }

    public signal void changed ();

    private HashTable<string, Device> devices = new HashTable<string, Device> (str_hash, str_equal);
    private DBusConnection bus;
    /* Avahi lives on the system bus; the portal and our own service on the session bus */
    private DBusConnection? system = null;
    private Settings settings;
    private Link? link;

    /* Now casting */
    private Device? target = null;
    private string mode = "";
    private string state = "";
    private string failure = "";
    private Channel? channel;
    private Soup.Server? web;
    private Subprocess? encoder;
    private uint32 sink_module = uint32.MAX;
    private string sink_name = "";
    private string previous_default = "";
    private string session_id = "";
    private string transport_id = "";
    private int request_counter = 1;
    private string? portal_session = null;
    private int starting = 0;

    public Cast (DBusConnection bus, Settings settings) {
        this.bus = bus;
        this.settings = settings;
    }

    /* JSON: the devices found and the ones added by hand: [{"id","name","model","ip","manual"}] */
    public string devices_json () {
        var list = new Json.Array ();
        var sorted = devices.get_values ();
        sorted.sort ((a, b) => strcmp (a.name.down (), b.name.down ()));
        foreach (var device in sorted) {
            var entry = new Json.Object ();
            entry.set_string_member ("id", device.id);
            entry.set_string_member ("name", device.name);
            entry.set_string_member ("model", device.model);
            entry.set_string_member ("ip", device.ip);
            entry.set_boolean_member ("manual", device.manual);
            list.add_object_element (entry);
        }

        var node = new Json.Node (Json.NodeType.ARRAY);
        node.set_array (list);
        return Json.to_string (node, false);
    }

    /* JSON: {"device","name","mode","state","error"}; state is "", "starting" or "casting" */
    public string state_json () {
        var object = new Json.Object ();
        object.set_string_member ("device", target != null ? target.id : "");
        object.set_string_member ("name", target != null ? target.name : "");
        object.set_string_member ("mode", mode);
        object.set_string_member ("state", state);
        object.set_string_member ("error", failure);
        var node = new Json.Node (Json.NodeType.OBJECT);
        node.set_object (object);
        return Json.to_string (node, false);
    }

    public void use_link (Link link) {
        this.link = link;
    }

    public void start_discovery () {
        // Devices added by hand
        try {
            foreach (var element in Json.from_string (settings.get_string ("cast-devices")).get_array ().get_elements ()) {
                var entry = element.get_object ();
                add_device (entry.get_string_member_with_default ("name", ""), "",
                            entry.get_string_member_with_default ("ip", ""), 8009, true);
            }
        } catch (Error e) {
            debug ("Saved cast devices: %s", e.message);
        }

        // Devices found on the network by Avahi
        try {
            system = Bus.get_sync (BusType.SYSTEM);
            var reply = system.call_sync ("org.freedesktop.Avahi", "/", "org.freedesktop.Avahi.Server", "ServiceBrowserNew",
                                       new Variant ("(iissu)", -1, -1, "_googlecast._tcp", "local", 0),
                                       new VariantType ("(o)"), DBusCallFlags.NO_AUTO_START, 3000);
            string path;
            reply.get ("(o)", out path);
            system.signal_subscribe ("org.freedesktop.Avahi", "org.freedesktop.Avahi.ServiceBrowser", "ItemNew", path, null,
                                  DBusSignalFlags.NONE, (c, sender, p, i, s, parameters) => {
                int interface_index, protocol;
                string name, type, domain;
                uint flags;
                parameters.get ("(iisssu)", out interface_index, out protocol, out name, out type, out domain, out flags);
                resolve.begin (interface_index, protocol, name, type, domain);
            });
            system.signal_subscribe ("org.freedesktop.Avahi", "org.freedesktop.Avahi.ServiceBrowser", "ItemRemove", path, null,
                                  DBusSignalFlags.NONE, (c, sender, p, i, s, parameters) => {
                int interface_index, protocol;
                string name, type, domain;
                uint flags;
                parameters.get ("(iisssu)", out interface_index, out protocol, out name, out type, out domain, out flags);
                forget_found (name);
            });
        } catch (Error e) {
            debug ("Looking for Cast devices: %s", e.message);
        }
    }

    private async void resolve (int interface_index, int protocol, string name, string type, string domain) {
        try {
            var reply = yield system.call ("org.freedesktop.Avahi", "/", "org.freedesktop.Avahi.Server", "ResolveService",
                                        new Variant ("(iisssiu)", interface_index, protocol, name, type, domain, 0, 0),
                                        new VariantType ("(iissssisqaayu)"), DBusCallFlags.NO_AUTO_START, 5000);
            int i1, i2, aprotocol;
            string n, t, d, host, address;
            uint16 port;
            uint flags;
            Variant texts;
            reply.get ("(iissssisq@aayu)", out i1, out i2, out n, out t, out d, out host, out aprotocol, out address,
                       out port, out texts, out flags);
            string[] records = {};
            for (size_t k = 0; k < texts.n_children (); k++) {
                var bytes = texts.get_child_value (k);
                var text = new StringBuilder ();
                for (size_t b = 0; b < bytes.n_children (); b++) {
                    text.append_c ((char) bytes.get_child_value (b).get_byte ());
                }

                records += text.str;
            }

            var friendly = CastProtocol.text_value (records, "fn") ?? name;
            var model = CastProtocol.text_value (records, "md") ?? "";
            // Only addresses on the local network are used, and only version 4 for now
            if (aprotocol == 0 && Rules.is_ip (address)) {
                add_device (friendly, model, address, port, false, CastProtocol.text_value (records, "id") ?? name);
            }
        } catch (Error e) {
            debug ("Resolving %s: %s", name, e.message);
        }
    }

    private void forget_found (string service_name) {
        foreach (var id in devices.get_keys_as_array ()) {
            var device = devices[id];
            if (!device.manual && (id == service_name || device.name == service_name) && target != device) {
                devices.remove (id);
                changed ();
            }
        }
    }

    private void add_device (string name, string model, string ip, uint16 port, bool manual, string? key = null) {
        if (!Rules.is_ip (ip) || name.strip () == "") {
            return;
        }

        var device = new Device ();
        device.id = "cast-" + Rules.slug (key ?? ip);
        device.name = name.strip ().substring (0, int.min (name.strip ().length, 60));
        device.model = model;
        device.ip = ip;
        device.port = port == 0 ? 8009 : port;
        device.manual = manual;
        devices[device.id] = device;
        changed ();
    }

    /* Adds a device by its address, for networks that do not announce them */
    public void add_manual (string name, string ip) throws Error {
        if (!Rules.is_ip (ip)) {
            throw new DBusError.INVALID_ARGS ("Not an address");
        }

        add_device (name.strip () == "" ? ip : name, "", ip, 8009, true);
        save_manual ();
    }

    public void remove_manual (string id) {
        var device = devices[id];
        if (device != null && device.manual && device != target) {
            devices.remove (id);
            save_manual ();
            changed ();
        }
    }

    private void save_manual () {
        var list = new Json.Array ();
        foreach (var device in devices.get_values ()) {
            if (device.manual) {
                var entry = new Json.Object ();
                entry.set_string_member ("name", device.name);
                entry.set_string_member ("ip", device.ip);
                list.add_object_element (entry);
            }
        }

        var node = new Json.Node (Json.NodeType.ARRAY);
        node.set_array (list);
        settings.set_string ("cast-devices", Json.to_string (node, false));
    }

    /* Plays this computer's sound on the device. @what: "audio", or "screen" for the picture of a screen or window with
     * it. The other outputs go quiet while it plays: a program that was playing moves to a cast output. */
    public async void start (string device_id, string what) throws Error {
        var device = devices[device_id];
        if (device == null) {
            throw new DBusError.INVALID_ARGS ("Not a device that can be cast to");
        }

        if (what != "audio" && what != "screen") {
            throw new DBusError.INVALID_ARGS ("Cast audio or the screen");
        }

        if (link == null) {
            throw new IOError.NOT_CONNECTED ("The sound system is not running");
        }

        if (target != null) {
            yield stop ();
        }

        var ticket = ++starting;
        target = device;
        mode = what;
        state = "starting";
        failure = "";
        changed ();
        try {
            yield run (device, what, ticket);
        } catch (Error e) {
            var text = e.message;
            yield stop ();
            failure = text;
            changed ();
            throw e;
        }
    }

    private async void run (Device device, string what, int ticket) throws Error {
        // Something for sound to go to, whose own monitor is what is sent
        sink_name = OUTPUT_PREFIX + Rules.slug (device.name);
        sink_module = yield link.load_module ("module-null-sink",
                                              "sink_name=%s sink_properties=device.description=\"%s\"".printf (
                                                  sink_name, "Cast to " + Chains.text_value (device.name)));
        if (sink_module == uint32.MAX) {
            throw new IOError.FAILED ("The sound system could not make an output for casting");
        }

        previous_default = yield link.default_sink ();
        yield link.set_default_sink (sink_name);

        string? video_fd_node = null;
        int video_fd = -1;
        if (what == "screen") {
            var picked = yield pick_screen ();
            video_fd_node = picked.node;
            video_fd = picked.fd;
        }

        var chan = new Channel ();
        if (!(yield chan.connect_to (device.ip, device.port))) {
            throw new IOError.HOST_UNREACHABLE ("Could not reach %s".printf (device.name));
        }

        channel = chan;
        chan.closed.connect (() => {
            if (channel == chan && target != null) {
                stop.begin ();
            }
        });

        // The web address the device fetches from: this computer, on the address it reached the device from
        var url = yield open_web (device, what, chan.local_address, video_fd_node, video_fd);

        chan.send ("sender-0", "receiver-0", CastProtocol.CONNECTION, CastProtocol.connect_payload ());
        var launched = yield wait_for_launch (chan);
        if (!launched) {
            throw new IOError.TIMED_OUT ("%s did not start the player".printf (device.name));
        }

        if (ticket != starting) {
            return;
        }

        chan.send ("sender-0", transport_id, CastProtocol.CONNECTION, CastProtocol.connect_payload ());
        chan.send ("sender-0", transport_id, CastProtocol.MEDIA,
                   CastProtocol.load_payload (session_id, url, what == "screen" ? "video/webm" : "audio/mpeg",
                                              what == "screen" ? "Screen" : "Sound from this computer", request_counter++));
        state = "casting";
        changed ();
    }

    private async bool wait_for_launch (Channel chan) {
        bool done = false;
        bool got = false;
        SourceFunc resume = wait_for_launch.callback;
        var handler = chan.received.connect ((message) => {
            string session = "";
            string transport = "";
            if (!got && message.name_space == CastProtocol.RECEIVER
                && CastProtocol.app_from_status (message.payload, out session, out transport)) {
                session_id = session;
                transport_id = transport;
                got = true;
                if (!done) {
                    done = true;
                    Idle.add ((owned) resume);
                }
            }
        });
        var timer = Timeout.add_seconds (SECONDS_TO_ANSWER, () => {
            if (!done) {
                done = true;
                Idle.add ((owned) resume);
            }

            return Source.REMOVE;
        });
        chan.send ("sender-0", "receiver-0", CastProtocol.RECEIVER, CastProtocol.launch_payload (request_counter++));
        yield;
        if (got) {
            Source.remove (timer);
        }

        chan.disconnect (handler);
        return got;
    }

    public async void stop () {
        starting++;
        if (channel != null) {
            var chan = channel;
            channel = null;
            if (session_id != "") {
                chan.send ("sender-0", "receiver-0", CastProtocol.RECEIVER,
                           CastProtocol.stop_payload (session_id, request_counter++));
            }

            // Let the stop message out before the connection closes
            yield pause (150);
            chan.close ();
        }

        session_id = "";
        transport_id = "";
        if (encoder != null) {
            encoder.force_exit ();
            encoder = null;
        }

        if (web != null) {
            web.disconnect ();
            web = null;
        }

        if (portal_session != null) {
            try {
                yield bus.call ("org.freedesktop.portal.Desktop", portal_session, "org.freedesktop.portal.Session", "Close",
                                null, null, DBusCallFlags.NO_AUTO_START, 2000);
            } catch (Error e) {
                debug ("Closing the screen share: %s", e.message);
            }

            portal_session = null;
        }

        if (link != null) {
            if (previous_default != "" && (yield link.default_sink ()) == sink_name) {
                yield link.set_default_sink (previous_default);
            }

            if (sink_module != uint32.MAX) {
                yield link.unload_module (sink_module);
            }
        }

        sink_module = uint32.MAX;
        previous_default = "";
        target = null;
        mode = "";
        state = "";
        changed ();
    }

    private async void pause (uint ms) {
        Timeout.add (ms, () => {
            pause.callback ();
            return Source.REMOVE;
        });
        yield;
    }

    /* Starts the web server that gives the device the sound (and picture); returns the address to tell it */
    private async string open_web (Device device, string what, string local_address, string? node, int fd) throws Error {
        web = new Soup.Server (null);
        var path = what == "screen" ? "/cast.webm" : "/cast.mp3";
        var remote_ip = device.ip;
        var monitor = sink_name + ".monitor";
        web.add_handler (path, (server, message, request_path, query) => {
            // Only the device that is being cast to may fetch
            if (message.get_remote_host () != remote_ip) {
                message.set_status (403, null);
                return;
            }

            serve.begin (message, what, monitor, node, fd);
        });
        web.listen (new InetSocketAddress.from_string (local_address, 0), 0);
        uint16 port = 0;
        foreach (var uri in web.get_uris ()) {
            port = (uint16) uri.get_port ();
        }

        if (port == 0) {
            throw new IOError.FAILED ("Could not open a port to send sound from");
        }

        return "http://%s:%u%s".printf (local_address, port, path);
    }

    private async void serve (Soup.ServerMessage message, string what, string monitor, string? node, int fd) {
        message.set_status (200, null);
        var headers = message.get_response_headers ();
        headers.set_encoding (Soup.Encoding.CHUNKED);
        headers.append ("Cache-Control", "no-store");
        headers.set_content_type (what == "screen" ? "video/webm" : "audio/mpeg", null);
        message.pause ();

        string[] argv;
        if (what == "screen" && node != null) {
            argv = { "gst-launch-1.0", "-q", "webmmux", "streamable=true", "name=mux", "!", "fdsink", "fd=1",
                     "pipewiresrc", "fd=3", "path=" + node, "do-timestamp=true", "!", "queue", "!", "videoconvert", "!",
                     "videoscale", "add-borders=true", "!", "video/x-raw,width=1280,height=720", "!", "vp8enc",
                     "deadline=1", "cpu-used=8", "target-bitrate=3000000", "keyframe-max-dist=60", "!", "queue", "!",
                     "mux.", "pulsesrc", "device=" + monitor, "do-timestamp=true", "!", "queue", "!", "audioconvert", "!",
                     "audioresample", "!", "opusenc", "bitrate=128000", "!", "queue", "!", "mux." };
        } else {
            argv = { "gst-launch-1.0", "-q", "pulsesrc", "device=" + monitor, "do-timestamp=true", "!", "audioconvert", "!",
                     "audioresample", "!", "audio/x-raw,rate=44100,channels=2", "!", "lamemp3enc", "cbr=true",
                     "bitrate=192", "!", "fdsink", "fd=1" };
        }

        try {
            var launcher = new SubprocessLauncher (SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_SILENCE);
            if (fd >= 0) {
                launcher.take_fd (Posix.dup (fd), 3);
            }

            encoder = launcher.spawnv (argv);
        } catch (Error e) {
            warning ("Starting the encoder: %s", e.message);
            message.set_status (500, null);
            message.unpause ();
            return;
        }

        var process = encoder;
        bool gone = false;
        message.finished.connect (() => {
            gone = true;
            if (encoder == process) {
                process.force_exit ();
            }
        });
        message.disconnected.connect (() => {
            gone = true;
            process.force_exit ();
        });

        var input = process.get_stdout_pipe ();
        var body = message.get_response_body ();
        body.set_accumulate (false);
        try {
            while (!gone) {
                var chunk = yield input.read_bytes_async (16384);
                if (chunk.get_size () == 0) {
                    break;
                }

                body.append_bytes (chunk);
                message.unpause ();
                // Wait until it has been sent, so a slow device does not make this grow without end
                yield written (message);
                if (!gone) {
                    message.pause ();
                }
            }
        } catch (Error e) {
            debug ("Sending: %s", e.message);
        }

        body.complete ();
        message.unpause ();
        if (channel != null && target != null && encoder == process) {
            // The stream ended by itself
            stop.begin ();
        }
    }

    private async void written (Soup.ServerMessage message) {
        ulong sent = 0;
        ulong sent_data = 0;
        ulong gone = 0;
        uint timer = 0;
        bool done = false;
        SourceFunc resume = written.callback;
        SourceFunc finish = () => {
            if (!done) {
                done = true;
                message.disconnect (sent);
                message.disconnect (sent_data);
                message.disconnect (gone);
                if (timer != 0) {
                    Source.remove (timer);
                }

                Idle.add ((owned) resume);
            }

            return Source.REMOVE;
        };
        sent = message.wrote_chunk.connect (() => finish ());
        sent_data = message.wrote_body_data.connect ((count) => finish ());
        gone = message.disconnected.connect (() => finish ());
        // If the server never says it wrote, carry on: the encoder only makes sound as fast as it plays
        timer = Timeout.add (250, () => {
            timer = 0;
            return finish ();
        });
        yield;
    }

    private struct Screen {
        public string node;
        public int fd;
    }

    /* Asks the user which screen or window to share, through the desktop's own picker; returns what to read it from */
    private async Screen pick_screen () throws Error {
        var portal = "org.freedesktop.portal.Desktop";
        var path = "/org/freedesktop/portal/desktop";
        var iface = "org.freedesktop.portal.ScreenCast";
        var sender = bus.get_unique_name ().substring (1).replace (".", "_");
        var token = "oculus%u".printf (Random.next_int ());

        var create = yield portal_request (sender, token + "a", (handle) => {
            var options = new VariantBuilder (new VariantType ("a{sv}"));
            options.add ("{sv}", "handle_token", new Variant.string (handle));
            options.add ("{sv}", "session_handle_token", new Variant.string (token + "s"));
            bus.call_sync (portal, path, iface, "CreateSession", new Variant ("(a{sv})", options), null,
                           DBusCallFlags.NONE, -1, null);
        });
        var session = create.lookup_value ("session_handle", VariantType.STRING).get_string ();
        portal_session = session;

        yield portal_request (sender, token + "b", (handle) => {
            var options = new VariantBuilder (new VariantType ("a{sv}"));
            options.add ("{sv}", "handle_token", new Variant.string (handle));
            options.add ("{sv}", "types", new Variant.uint32 (3));
            options.add ("{sv}", "multiple", new Variant.boolean (false));
            options.add ("{sv}", "cursor_mode", new Variant.uint32 (2));
            bus.call_sync (portal, path, iface, "SelectSources", new Variant ("(oa{sv})", session, options), null,
                           DBusCallFlags.NONE, -1, null);
        });

        var started = yield portal_request (sender, token + "c", (handle) => {
            var options = new VariantBuilder (new VariantType ("a{sv}"));
            options.add ("{sv}", "handle_token", new Variant.string (handle));
            bus.call_sync (portal, path, iface, "Start", new Variant ("(osa{sv})", session, "", options), null,
                           DBusCallFlags.NONE, -1, null);
        }, 120);
        var streams = started.lookup_value ("streams", null);
        if (streams == null || streams.n_children () == 0) {
            throw new IOError.CANCELLED ("No screen was chosen");
        }

        uint node_id = 0;
        streams.get_child_value (0).get ("(ua{sv})", out node_id, null);

        UnixFDList fds;
        var reply = yield bus.call_with_unix_fd_list (portal, path, iface, "OpenPipeWireRemote",
                                                      new Variant ("(oa{sv})", session, new VariantBuilder (new VariantType ("a{sv}"))),
                                                      new VariantType ("(h)"), DBusCallFlags.NONE, -1, null, null,
                                                      out fds);
        int handle_index;
        reply.get ("(h)", out handle_index);
        return Screen () {
            node = node_id.to_string (),
            fd = fds.get (handle_index)
        };
    }

    private delegate void PortalCall (string handle) throws Error;

    /* Calls a portal method that answers later, through a "Response" signal on a request object */
    private async VariantDict portal_request (string sender, string handle, owned PortalCall call, int seconds = 30) throws Error {
        var request_path = "/org/freedesktop/portal/desktop/request/%s/%s".printf (sender, handle);
        VariantDict? results = null;
        uint code = 2;
        SourceFunc resume = portal_request.callback;
        bool answered = false;
        var id = bus.signal_subscribe ("org.freedesktop.portal.Desktop", "org.freedesktop.portal.Request", "Response",
                                       request_path, null, DBusSignalFlags.NONE, (c, s, p, i, n, parameters) => {
            Variant details;
            parameters.get ("(u@a{sv})", out code, out details);
            results = new VariantDict (details);
            if (!answered) {
                answered = true;
                Idle.add ((owned) resume);
            }
        });
        var timer = Timeout.add_seconds (seconds, () => {
            if (!answered) {
                answered = true;
                Idle.add ((owned) resume);
            }

            return Source.REMOVE;
        });
        try {
            call (handle);
        } catch (Error e) {
            bus.signal_unsubscribe (id);
            Source.remove (timer);
            throw e;
        }

        yield;
        bus.signal_unsubscribe (id);
        Source.remove (timer);
        if (results == null || code == 1) {
            throw new IOError.CANCELLED ("No screen was chosen");
        }

        if (code != 0) {
            throw new IOError.FAILED ("The desktop would not share the screen");
        }

        return results;
    }
}
