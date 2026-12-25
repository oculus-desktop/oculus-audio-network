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
    /* A Chromecast can get stuck on a piece shorter than a few seconds, so a song's piece is never shorter than this, and
     * a quick run through several songs becomes one piece */
    private const int64 MIN_PIECE = 8 * Stream.BYTES_PER_SECOND;
    /* The device does not play a piece until it has several seconds of it, and at the pace the sound is made it never gets
     * them. So it is given the first piece only once this much is made, and then runs this far behind. */
    private const int64 PREROLL = 8 * Stream.BYTES_PER_SECOND;
    /* How long the device may sit buffering without moving before its queue is started over */
    private const int64 STALLED = 20 * 1000000;

    public class Device {
        public string id;
        public string name;
        public string model = "";
        public string ip;
        public uint16 port = 8009;
        /* Added by hand rather than found on the network */
        public bool manual = false;
        /* What the network calls its service, "" if added by hand */
        public string service = "";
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

    /* Audio: what is encoded is kept, and each song is sent to the device as a piece of it with its own title and cover */
    private class Segment {
        public int id;
        public int64 start;
        public int64 end = -1;
        public Mpris.Track? track;
        /* The cover: a web address the device reaches itself, or a picture on this computer that is served to it */
        public string art_remote = "";
        public string art_file = "";
        /* The number the device gave it, 0 until it has */
        public int item = 0;
    }

    public signal void progress ();

    private Mpris? mpris;
    private Stream? stream;
    private Subprocess? capture;
    private GenericArray<Segment> segments = new GenericArray<Segment> ();
    private int next_segment = 1;
    private Queue<Segment> awaiting_item = new Queue<Segment> ();
    private Queue<Segment> unsent = new Queue<Segment> ();
    private int media_session = 0;
    private Segment? shown = null;
    private string device_state = "";
    private bool seen_playing = false;
    private string web_base = "";
    private uint poll_source = 0;
    private uint change_source = 0;
    private int64 change_position = -1;
    private int64 change_time = 0;
    private int64 last_progress = 0;
    private double last_time = 0;
    private int last_item = 0;
    private int restarts = 0;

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
            entry.set_double_member ("timing", timing_for (device.id));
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
        object.set_boolean_member ("tracking", mode == "audio" && state != "" && tracking_enabled ());
        object.set_string_member ("player_state", device_state);
        var heard = shown ?? (segments.length > 0 ? segments[0] : null);
        if (mode == "audio" && state != "" && heard != null && heard.track != null) {
            var track = new Json.Object ();
            track.set_string_member ("title", heard.track.title);
            track.set_string_member ("artist", heard.track.artist);
            track.set_string_member ("album", heard.track.album);
            track.set_string_member ("art", heard.track.art_url);
            object.set_object_member ("track", track);
        }

        var node = new Json.Node (Json.NodeType.OBJECT);
        node.set_object (object);
        return Json.to_string (node, false);
    }

    public void use_link (Link link) {
        this.link = link;
    }

    public void use_mpris (Mpris mpris) {
        this.mpris = mpris;
        mpris.track_changed.connect ((track) => on_track_changed ());
    }

    private bool tracking_enabled () {
        return mpris != null && settings.get_boolean ("cast-show-now-playing");
    }

    /* Seconds to wait after a player announces a song before the piece is cut, for one that announces it early. It cannot be
     * negative: the device already has the sound up to the live edge, so cutting earlier would play the end of the last song
     * twice. */
    public double timing_for (string id) {
        try {
            return Json.from_string (settings.get_string ("cast-track-timing")).get_object ()
                    .get_double_member_with_default (id, 0.0).clamp (0.0, 2.0);
        } catch (Error e) {
            return 0.0;
        }
    }

    public void set_timing (string id, double seconds) throws Error {
        if (devices[id] == null) {
            throw new DBusError.INVALID_ARGS ("Not a device that can be cast to");
        }

        var all = new Json.Object ();
        try {
            all = Json.from_string (settings.get_string ("cast-track-timing")).get_object ();
        } catch (Error e) {
            debug ("Saved timings: %s", e.message);
        }

        all.set_double_member (id, seconds.clamp (0.0, 2.0));
        var node = new Json.Node (Json.NodeType.OBJECT);
        node.set_object (all);
        settings.set_string ("cast-track-timing", Json.to_string (node, false));
        changed ();
    }

    public void set_show_now_playing (bool show) {
        settings.set_boolean ("cast-show-now-playing", show);
        changed ();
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
                add_device (friendly, model, address, port, false, CastProtocol.text_value (records, "id") ?? name, name);
            }
        } catch (Error e) {
            debug ("Resolving %s: %s", name, e.message);
        }
    }

    private void forget_found (string service_name) {
        foreach (var id in devices.get_keys_as_array ()) {
            var device = devices[id];
            if (!device.manual && device.service == service_name && target != device) {
                devices.remove (id);
                changed ();
            }
        }
    }

    private void add_device (string name, string model, string ip, uint16 port, bool manual, string? key = null,
                             string service = "") {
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
        device.service = service;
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

        chan.received.connect ((message) => on_message (message));

        // The web address the device fetches from: this computer, on the address it reached the device from
        web_base = yield open_web (device, what, chan.local_address, video_fd_node, video_fd);

        chan.send ("sender-0", "receiver-0", CastProtocol.CONNECTION, CastProtocol.connect_payload ());
        var launched = yield wait_for_launch (chan);
        if (!launched) {
            throw new IOError.TIMED_OUT ("%s did not start the player".printf (device.name));
        }

        if (ticket != starting) {
            return;
        }

        chan.send ("sender-0", transport_id, CastProtocol.CONNECTION, CastProtocol.connect_payload ());
        if (what == "screen") {
            chan.send ("sender-0", transport_id, CastProtocol.MEDIA,
                       CastProtocol.load_payload (session_id, web_base + "/cast.webm", "video/webm", "Screen", request_counter++));
        } else {
            yield begin_audio (chan);
        }

        state = "casting";
        changed ();
    }

    /* Audio goes out as a queue with one piece for each song, each cut where the song starts in the sound */
    private async void begin_audio (Channel chan) {
        stream = new Stream ();
        stream.grew.connect (() => progress ());
        awaiting_item.clear ();
        unsent.clear ();
        segments = new GenericArray<Segment> ();
        next_segment = 1;
        media_session = 0;
        shown = null;
        device_state = "";
        seen_playing = false;
        last_progress = get_monotonic_time ();
        restarts = 0;

        Mpris.Track? track = null;
        if (tracking_enabled ()) {
            mpris.following = true;
            yield refresh_hints ();
            mpris.refresh ();
            track = mpris.playing_now ();
        }

        start_capture ();
        var waited = get_monotonic_time ();
        while (stream != null && stream.total < PREROLL && get_monotonic_time () - waited < 25 * 1000000) {
            yield wait_progress ();
        }

        if (stream == null || channel != chan) {
            return;
        }

        if (tracking_enabled ()) {
            track = mpris.playing_now () ?? track;
        }

        last_progress = get_monotonic_time ();
        var first = new_segment (0, track);
        chan.send ("sender-0", transport_id, CastProtocol.MEDIA,
                   CastProtocol.queue_load_payload (session_id, queue_item_for (first), request_counter++));
        poll_source = Timeout.add_seconds (2, () => {
            if (channel != null && transport_id != "" && stream != null && device_state != "PAUSED"
                && get_monotonic_time () - last_progress > STALLED) {
                restart_queue ();
            }

            if (channel != null && transport_id != "") {
                debug ("Sound made so far: %lld bytes (whole frames %lld)", stream != null ? stream.total : 0, stream != null ? stream.whole_end : 0);
                channel.send ("sender-0", transport_id, CastProtocol.MEDIA, CastProtocol.get_status_payload (request_counter++));
                refresh_hints.begin ();
            }

            if (channel == null) {
                // Gone by itself: stop() must not remove it again
                poll_source = 0;
                return Source.REMOVE;
            }

            return Source.CONTINUE;
        });
    }

    private async void refresh_hints () {
        if (mpris == null || link == null || sink_name == "") {
            return;
        }

        var found = yield link.hints_on_sink (sink_name);
        Mpris.Hint[] list = {};
        for (int i = 0; i < found.length; i++) {
            list += found[i];
        }

        mpris.use_hints (list);
    }

    private Segment new_segment (int64 start, Mpris.Track? track) {
        var segment = new Segment ();
        segment.id = next_segment++;
        segment.start = start;
        segment.track = track;
        if (track != null && track.art_url != "") {
            if (track.art_url.has_prefix ("http://") || track.art_url.has_prefix ("https://")) {
                segment.art_remote = track.art_url;
            } else if (track.art_url.has_prefix ("file://")) {
                segment.art_file = File.new_for_uri (track.art_url).get_path () ?? "";
            }
        }

        segments.add (segment);
        return segment;
    }

    private Json.Node queue_item_for (Segment segment, bool live = false) {
        var track = segment.track;
        var art = segment.art_remote != "" ? segment.art_remote
            : segment.art_file != "" ? "%s/art/%d".printf (web_base, segment.id) : "";
        return CastProtocol.queue_item ("%s/seg/%d.mp3".printf (web_base, segment.id),
                                        track != null ? track.title : "Sound from this computer",
                                        track != null ? track.artist : "", track != null ? track.album : "", art, segment.id,
                                        live);
    }

    private void start_capture () {
        string[] argv = { "gst-launch-1.0", "-q", "pulsesrc", "device=" + sink_name + ".monitor", "do-timestamp=true", "!",
                          "audioconvert", "!", "audioresample", "!", "audio/x-raw,rate=44100,channels=2", "!", "lamemp3enc",
                          "target=bitrate", "cbr=true", "bitrate=192", "!", "fdsink", "fd=1" };
        try {
            var launcher = new SubprocessLauncher (SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_SILENCE);
            capture = launcher.spawnv (argv);
            pump.begin (capture, stream);
        } catch (Error e) {
            warning ("Starting the encoder: %s", e.message);
            failure = "The sound could not be encoded";
            stop.begin ();
        }
    }

    private async void pump (Subprocess process, Stream into) {
        var input = process.get_stdout_pipe ();
        // For measuring: OCULUS_CAST_DUMP=<file> keeps a copy of the encoded sound
        FileOutputStream? dump = null;
        var dump_path = Environment.get_variable ("OCULUS_CAST_DUMP");
        if (dump_path != null) {
            try {
                dump = File.new_for_path (dump_path).replace (null, false, FileCreateFlags.NONE);
            } catch (Error e) {
                debug ("Dump: %s", e.message);
            }
        }

        try {
            while (true) {
                var chunk = yield input.read_bytes_async (16384);
                if (chunk.get_size () == 0) {
                    break;
                }

                into.add (chunk.get_data ());
                if (dump != null) {
                    dump.write (chunk.get_data ());
                }
            }
        } catch (Error e) {
            debug ("Reading the encoder: %s", e.message);
        }

        if (capture == process && target != null) {
            failure = "The sound stopped";
            stop.begin ();
        }
    }

    /* The player says a different song is playing. It is cut where the sound is now, and where it is heard on the device
     * is where that part of the sound is played, so nothing about the device's delay needs knowing. */
    private void on_track_changed () {
        if (mode != "audio" || state == "" || stream == null || !tracking_enabled ()) {
            return;
        }

        var offset = target != null ? timing_for (target.id) : 0.0;
        var now = get_monotonic_time ();
        if (change_source == 0) {
            change_position = stream.whole_end;
            change_time = now;
        } else {
            Source.remove (change_source);
        }

        // A player announces a change in steps, and a late offset waits until that part of the sound has been made
        var settle = now + 600000;
        var due = int64.max (settle, change_time + (int64) (offset * 1000000));
        change_source = Timeout.add ((uint) ((due - now) / 1000), () => {
            change_source = 0;
            cut_for_new_song (offset);
            return Source.REMOVE;
        });
    }

    private void cut_for_new_song (double offset) {
        if (stream == null || segments.length == 0 || channel == null) {
            return;
        }

        var last = segments[segments.length - 1];
        var track = mpris.playing_now () ?? mpris.current;
        if (track == null || (last.track != null && track.same_as (last.track))) {
            change_position = -1;
            return;
        }

        var cut = stream.cut_near (change_position, offset, last.start);
        var earliest = last.start + MIN_PIECE;
        if (cut < earliest) {
            if (stream.whole_end < earliest) {
                // Not enough of the last song has been made yet: cut when there is, with the song that is playing then
                change_source = Timeout.add (500, () => {
                    change_source = 0;
                    cut_for_new_song (offset);
                    return Source.REMOVE;
                });
                return;
            }

            cut = stream.cut_at_or_after (earliest);
        }

        change_position = -1;
        last.end = cut;
        var segment = new_segment (cut, track);
        debug ("New song \"%s\" cut at %lld (last piece from %lld)", track.title, cut, last.start);
        if (media_session == 0) {
            unsent.push_tail (segment);
        } else {
            send_insert (segment);
        }

        progress ();
        changed ();
    }

    /* The device is not moving: start its queue again from the sound being made now, with the song playing now */
    private void restart_queue () {
        last_progress = get_monotonic_time ();
        if (++restarts > 3) {
            failure = "%s stopped playing".printf (target != null ? target.name : "The device");
            stop.begin ();
            return;
        }

        debug ("The device is stuck; starting its queue again");
        var heard = segments.length > 0 ? segments[segments.length - 1].track : null;
        var track = tracking_enabled () ? (mpris.playing_now () ?? heard) : null;
        awaiting_item.clear ();
        unsent.clear ();
        media_session = 0;
        shown = null;
        device_state = "";
        seen_playing = false;
        if (segments.length > 0) {
            segments[segments.length - 1].end = stream.whole_end;
        }

        var first = new_segment (stream.whole_end, track);
        channel.send ("sender-0", transport_id, CastProtocol.MEDIA,
                      CastProtocol.queue_load_payload (session_id, queue_item_for (first, true), request_counter++));
        progress ();
        changed ();
    }

    private void send_insert (Segment segment) {
        awaiting_item.push_tail (segment);
        channel.send ("sender-0", transport_id, CastProtocol.MEDIA,
                      CastProtocol.queue_insert_payload (media_session, queue_item_for (segment), request_counter++));
    }

    private void on_message (CastProtocol.Message message) {
        if (message.name_space != CastProtocol.MEDIA || mode != "audio") {
            return;
        }

        foreach (var id in CastProtocol.inserted_items (message.payload)) {
            var segment = awaiting_item.pop_head ();
            if (segment != null) {
                segment.item = id;
            }
        }

        var status = CastProtocol.media_status_from (message.payload);
        if (status == null) {
            return;
        }

        if (status.media_session > 0 && media_session != status.media_session) {
            media_session = status.media_session;
            while (!unsent.is_empty ()) {
                send_insert (unsent.pop_head ());
            }
        }

        // The first piece is the one the device numbered first
        if (segments.length > 0 && segments[0].item == 0 && status.current_item != 0) {
            segments[0].item = status.current_item;
        }

        debug ("Device: %s %s item %d time %.1f (pieces %d)", status.player_state, status.idle_reason, status.current_item,
               status.current_time, segments.length);
        if (status.current_item != last_item || status.current_time > last_time + 0.01
            || (status.player_state == "PLAYING" && status.current_time >= last_time)) {
            last_progress = get_monotonic_time ();
        }

        last_item = status.current_item;
        last_time = status.current_time;
        device_state = status.player_state;
        if (status.player_state == "PLAYING") {
            seen_playing = true;
        }

        for (int i = 0; i < segments.length; i++) {
            if (segments[i].item == status.current_item && status.current_item != 0) {
                shown = segments[i];
            }
        }

        if (status.player_state == "IDLE" && state != "") {
            var reason = status.idle_reason;
            if (reason == "ERROR") {
                failure = "%s could not play the sound".printf (target != null ? target.name : "The device");
                stop.begin ();
            } else if ((reason == "INTERRUPTED" || reason == "CANCELLED") && seen_playing) {
                // Something else was cast to the device
                stop.begin ();
            } else if (reason == "FINISHED" && shown != null && shown == segments[segments.length - 1]) {
                failure = "%s stopped playing".printf (target != null ? target.name : "The device");
                stop.begin ();
            }
        }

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
        if (poll_source != 0) {
            Source.remove (poll_source);
            poll_source = 0;
        }

        if (change_source != 0) {
            Source.remove (change_source);
            change_source = 0;
        }

        if (mpris != null) {
            mpris.following = false;
        }

        if (capture != null) {
            capture.force_exit ();
            capture = null;
        }

        stream = null;
        segments = new GenericArray<Segment> ();
        awaiting_item.clear ();
        unsent.clear ();
        media_session = 0;
        shown = null;
        device_state = "";
        progress ();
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

    /* Starts the web server that gives the device the sound (and picture); returns the address the pieces are below */
    private async string open_web (Device device, string what, string local_address, string? node, int fd) throws Error {
        web = new Soup.Server (null);
        var remote_ip = device.ip;
        var monitor = sink_name + ".monitor";
        if (what == "screen") {
            web.add_handler ("/cast.webm", (server, message, request_path, query) => {
                // Only the device that is being cast to may fetch
                if (message.get_remote_host () != remote_ip) {
                    message.set_status (403, null);
                    return;
                }

                serve.begin (message, what, monitor, node, fd);
            });
        } else {
            web.add_handler ("/seg/", (server, message, request_path, query) => {
                var segment = segment_for (request_path, "/seg/");
                if (message.get_remote_host () != remote_ip || stream == null) {
                    message.set_status (403, null);
                } else if (segment == null) {
                    message.set_status (404, null);
                } else {
                    serve_segment.begin (message, segment);
                }
            });
            web.add_handler ("/art/", (server, message, request_path, query) => {
                var segment = segment_for (request_path, "/art/");
                if (message.get_remote_host () != remote_ip) {
                    message.set_status (403, null);
                } else if (segment == null || segment.art_file == "") {
                    message.set_status (404, null);
                } else {
                    serve_art.begin (message, segment);
                }
            });
        }

        web.listen (new InetSocketAddress.from_string (local_address, 0), 0);
        uint16 port = 0;
        foreach (var uri in web.get_uris ()) {
            port = (uint16) uri.get_port ();
        }

        if (port == 0) {
            throw new IOError.FAILED ("Could not open a port to send sound from");
        }

        return "http://%s:%u".printf (local_address, port);
    }

    /* The piece a path such as /seg/3.mp3 names; null if there is none */
    private Segment? segment_for (string path, string prefix) {
        var name = path.substring (prefix.length);
        var dot = name.index_of_char ('.');
        if (dot >= 0) {
            name = name.substring (0, dot);
        }

        int64 id;
        if (!int64.try_parse (name, out id)) {
            return null;
        }

        for (int i = 0; i < segments.length; i++) {
            if (segments[i].id == id) {
                return segments[i];
            }
        }

        return null;
    }

    /* A song's piece of the sound, from where it starts to where the next song starts (or as it is made, for the last) */
    private async void serve_segment (Soup.ServerMessage message, Segment segment) {
        var source = stream;
        message.set_status (200, null);
        var headers = message.get_response_headers ();
        headers.set_encoding (Soup.Encoding.CHUNKED);
        headers.append ("Cache-Control", "no-store");
        headers.set_content_type ("audio/mpeg", null);
        message.pause ();

        bool gone = false;
        message.finished.connect (() => gone = true);
        message.disconnected.connect (() => gone = true);
        var body = message.get_response_body ();
        body.set_accumulate (false);
        int64 position = segment.start;
        while (!gone && source != null && stream == source) {
            position = source.start_of (position);
            var chunk = source.read (position, segment.end, 16384);
            if (chunk == null) {
                if (segment.end >= 0 && position >= segment.end) {
                    break;
                }

                yield wait_progress ();
                continue;
            }

            position += (int64) chunk.get_size ();
            body.append_bytes (chunk);
            message.unpause ();
            yield written (message);
            if (!gone) {
                message.pause ();
            }
        }

        body.complete ();
        message.unpause ();
    }

    /* Waits for more sound to be made, or for a piece to be given its end; never for long */
    private async void wait_progress () {
        ulong hook = 0;
        uint timer = 0;
        bool done = false;
        SourceFunc resume = wait_progress.callback;
        SourceFunc finish = () => {
            if (!done) {
                done = true;
                disconnect (hook);
                if (timer != 0) {
                    Source.remove (timer);
                }

                Idle.add ((owned) resume);
            }

            return Source.REMOVE;
        };
        hook = progress.connect (() => finish ());
        timer = Timeout.add (1500, () => {
            timer = 0;
            return finish ();
        });
        yield;
    }

    /* A cover from this computer, if it is a picture and not large */
    private async void serve_art (Soup.ServerMessage message, Segment segment) {
        message.pause ();
        try {
            var file = File.new_for_path (segment.art_file);
            var info = yield file.query_info_async (FileAttribute.STANDARD_SIZE, FileQueryInfoFlags.NONE);
            if (info.get_size () > 5 * 1024 * 1024) {
                throw new IOError.FAILED ("Too large");
            }

            uint8[] data;
            yield file.load_contents_async (null, out data, null);
            bool uncertain;
            var type = ContentType.guess (null, data, out uncertain);
            var mime = ContentType.get_mime_type (type) ?? "";
            if (mime != "image/png" && mime != "image/jpeg" && mime != "image/webp" && mime != "image/gif") {
                throw new IOError.FAILED ("Not a picture");
            }

            message.set_status (200, null);
            message.get_response_headers ().set_content_type (mime, null);
            message.get_response_body ().append_take ((owned) data);
        } catch (Error e) {
            debug ("Cover %s: %s", segment.art_file, e.message);
            message.set_status (404, null);
        }

        message.unpause ();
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
        uint timer = 0;
        timer = Timeout.add_seconds (seconds, () => {
            timer = 0;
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
        if (timer != 0) {
            Source.remove (timer);
        }
        if (results == null || code == 1) {
            throw new IOError.CANCELLED ("No screen was chosen");
        }

        if (code != 0) {
            throw new IOError.FAILED ("The desktop would not share the screen");
        }

        return results;
    }
}
