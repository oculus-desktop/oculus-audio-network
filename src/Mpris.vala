/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

/* What the music players on this desktop say they are playing (MPRIS), and which of them is the one being heard on the
 * output that is being cast. */
public class AudioNetwork.Mpris : Object {
    public class Track : Object {
        public string title = "";
        public string artist = "";
        public string album = "";
        public string art_url = "";
        public string id = "";

        /* The same song, for telling a new one from the same one described again */
        public bool same_as (Track? other) {
            return other != null && title == other.title && artist == other.artist && album == other.album && id == other.id;
        }
    }

    /* What the sound system knows of a program that plays to the cast output, for finding its player */
    public class Hint : Object {
        public uint pid = 0;
        public string name = "";
        public string binary = "";
        public string app_id = "";
    }

    private class Player : Object {
        public string name;
        public string owner = "";
        public DBusProxy? proxy;
        public string identity = "";
        public string desktop_entry = "";
        public uint pid = 0;
        public bool playing = false;
        /* Order in which players started playing; the larger is the later */
        public int64 started = 0;
        public Track? track;
    }

    /* The song that is playing in the player chosen for casting changed */
    public signal void track_changed (Track? track);

    private const string PREFIX = "org.mpris.MediaPlayer2.";

    private DBusConnection bus;
    private HashTable<string, Player> players = new HashTable<string, Player> (str_hash, str_equal);
    private Hint[] hints = {};
    private Track? announced = null;
    private string chosen = "";
    private uint choose_source = 0;

    public Mpris (DBusConnection bus) {
        this.bus = bus;
    }

    /* The song now being announced */
    public Track? current { get { return announced; } }

    public async void watch () {
        bus.signal_subscribe ("org.freedesktop.DBus", "org.freedesktop.DBus", "NameOwnerChanged", "/org/freedesktop/DBus",
                              null, DBusSignalFlags.NONE, (c, s, p, i, n, parameters) => {
            string name, old_owner, new_owner;
            parameters.get ("(sss)", out name, out old_owner, out new_owner);
            if (!name.has_prefix (PREFIX)) {
                return;
            }

            if (new_owner == "") {
                forget (name);
            } else {
                add.begin (name);
            }
        });

        try {
            var reply = yield bus.call ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "ListNames",
                                        null, new VariantType ("(as)"), DBusCallFlags.NONE, 3000);
            foreach (var name in reply.get_child_value (0).get_strv ()) {
                if (name.has_prefix (PREFIX)) {
                    yield add (name);
                }
            }
        } catch (Error e) {
            debug ("Listing players: %s", e.message);
        }
    }

    /* Which programs are playing to the cast output now; the player of one of them is the one to follow */
    public void use_hints (Hint[] hints) {
        this.hints = hints;
        schedule_choose ();
    }

    /* Starts or stops following; nothing is announced while it is off */
    public bool following { get; set; default = false; }

    private async void add (string name) {
        if (players.contains (name)) {
            return;
        }

        var player = new Player ();
        player.name = name;
        players[name] = player;
        try {
            player.proxy = yield new DBusProxy (bus, DBusProxyFlags.NONE, null, name, "/org/mpris/MediaPlayer2",
                                                "org.mpris.MediaPlayer2.Player", null);
            player.owner = player.proxy.get_name_owner () ?? "";
            player.proxy.g_properties_changed.connect (() => {
                read (player);
                schedule_choose ();
            });
            read (player);

            var root = yield new DBusProxy (bus, DBusProxyFlags.NONE, null, name, "/org/mpris/MediaPlayer2",
                                            "org.mpris.MediaPlayer2", null);
            var identity = root.get_cached_property ("Identity");
            player.identity = identity != null ? identity.get_string () : "";
            var entry = root.get_cached_property ("DesktopEntry");
            player.desktop_entry = entry != null ? entry.get_string () : "";

            var pid = yield bus.call ("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
                                      "GetConnectionUnixProcessID", new Variant ("(s)", name), new VariantType ("(u)"),
                                      DBusCallFlags.NONE, 2000);
            pid.get ("(u)", out player.pid);
        } catch (Error e) {
            debug ("Reading player %s: %s", name, e.message);
        }

        schedule_choose ();
    }

    private void forget (string name) {
        players.remove (name);
        schedule_choose ();
    }

    private void read (Player player) {
        if (player.proxy == null) {
            return;
        }

        var status = player.proxy.get_cached_property ("PlaybackStatus");
        var playing = status != null && status.get_string () == "Playing";
        if (playing && !player.playing) {
            player.started = get_monotonic_time ();
        }

        player.playing = playing;
        var metadata = player.proxy.get_cached_property ("Metadata");
        if (metadata == null) {
            player.track = null;
            return;
        }

        var track = new Track ();
        var dict = new VariantDict (metadata);
        track.title = text (dict, "xesam:title");
        track.album = text (dict, "xesam:album");
        track.art_url = text (dict, "mpris:artUrl");
        track.id = text (dict, "mpris:trackid");
        var artists = dict.lookup_value ("xesam:artist", null);
        if (artists != null) {
            if (artists.is_of_type (VariantType.STRING_ARRAY)) {
                track.artist = string.joinv (", ", artists.get_strv ());
            } else if (artists.is_of_type (VariantType.STRING)) {
                track.artist = artists.get_string ();
            }
        }

        player.track = track.title != "" ? track : null;
    }

    private string text (VariantDict dict, string key) {
        var value = dict.lookup_value (key, null);
        if (value == null) {
            return "";
        }

        if (value.is_of_type (VariantType.STRING) || value.is_of_type (VariantType.OBJECT_PATH)) {
            return value.get_string ();
        }

        return "";
    }

    /* Players often announce a change in several steps; look once things have settled */
    private void schedule_choose () {
        if (choose_source != 0) {
            return;
        }

        choose_source = Timeout.add (120, () => {
            choose_source = 0;
            choose ();
            return Source.REMOVE;
        });
    }

    /* How well a player matches the programs playing to the cast output: 0 for not at all */
    private int match (Player player) {
        int best = 0;
        foreach (var hint in hints) {
            if (hint.pid != 0 && hint.pid == player.pid) {
                best = int.max (best, 3);
            }

            var identity = player.identity.down ();
            var desktop = player.desktop_entry.down ();
            if (identity != "" && (identity == hint.name.down () || identity == hint.binary.down ())) {
                best = int.max (best, 2);
            }

            if (hint.app_id != "" && desktop != "" && (desktop == hint.app_id.down () || hint.app_id.down ().has_suffix ("." + desktop)
                                                         || desktop.has_suffix ("." + hint.app_id.down ()))) {
                best = int.max (best, 2);
            }

            // The bus name usually ends in the player's own name
            var short_name = player.name.substring (PREFIX.length).down ();
            if (hint.binary != "" && short_name.has_prefix (hint.binary.down ())) {
                best = int.max (best, 1);
            }
        }

        return best;
    }

    private Player? select () {
        Player? pick = null;
        int pick_match = -1;
        foreach (var player in players.get_values ()) {
            if (!player.playing || player.track == null) {
                continue;
            }

            var score = match (player);
            if (pick == null || score > pick_match || (score == pick_match && player.started > pick.started)) {
                pick = player;
                pick_match = score;
            }
        }

        return pick;
    }

    /* The song playing in the player behind the cast output; null if none is playing */
    public Track? playing_now () {
        var pick = select ();
        return pick != null ? pick.track : null;
    }

    private void choose () {
        var pick = select ();
        if (pick == null) {
            // Nothing is playing: what was last announced stays what the device shows
            return;
        }

        chosen = pick.name;
        if (!pick.track.same_as (announced) || (announced != null && announced.art_url == "" && pick.track.art_url != "")) {
            var changed_song = !pick.track.same_as (announced);
            announced = pick.track;
            if (following && changed_song) {
                track_changed (announced);
            }
        }
    }

    /* Look again now, as when casting starts */
    public void refresh () {
        choose ();
    }
}
