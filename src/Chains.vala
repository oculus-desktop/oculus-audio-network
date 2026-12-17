/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

/* Sound that is changed on its way out or in (equalizer, night mode, a cleaned microphone) runs as a small PipeWire
 * filter-chain made from a generated configuration. These write that text; nothing here talks to the sound system. */
namespace AudioNetwork.Chains {
    public const string[] EQ_PRESETS = { "flat", "bass", "voice", "treble" };
    /* The ten bands of the equalizer, in hertz */
    public const double[] EQ_FREQUENCIES = { 31, 62, 125, 250, 500, 1000, 2000, 4000, 8000, 16000 };
    public const double EQ_LIMIT = 12.0;
    public const string COMPRESSOR_PLUGIN = "sc4m_1916";

    /* A node name that is safe to write into a configuration: no quotes, spaces or anything that could end a value */
    public bool is_safe_name (string name) {
        if (name.length == 0 || name.length > 200) {
            return false;
        }

        for (int i = 0; i < name.length; i++) {
            var c = name[i];
            bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
                || c == '.' || c == '_' || c == '-' || c == ':' || c == '@' || c == '+';
            if (!ok) {
                return false;
            }
        }

        return true;
    }

    /* Text for a quoted value: quotes, backslashes and control characters are dropped */
    public string text_value (string text) {
        var builder = new StringBuilder ();
        for (int i = 0; i < text.length && builder.len < 120; i++) {
            var c = text[i];
            if (c >= 0x20 && c != '"' && c != '\\' && c != 0x7f) {
                builder.append_c (c);
            }
        }

        return builder.str;
    }

    public double[] preset_gains (string preset) {
        switch (preset) {
            case "bass": return { 6, 5, 4, 2, 0, 0, 0, 0, 0, 0 };
            case "voice": return { -3, -2, -1, 1, 3, 4, 3, 1, 0, -1 };
            case "treble": return { 0, 0, 0, 0, 0, 1, 2, 4, 5, 6 };
            default: return { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        }
    }

    public bool is_flat (double[] gains) {
        foreach (var gain in gains) {
            if (Math.fabs (gain) > 0.05) {
                return false;
            }
        }

        return true;
    }

    /* The gains the user set, kept inside what the filters take; ten of them, or flat if it is not ten */
    public double[] clean_gains (double[] gains) {
        var result = new double[10];
        if (gains.length == 10) {
            for (int i = 0; i < 10; i++) {
                result[i] = gains[i].is_finite () ? gains[i].clamp (-EQ_LIMIT, EQ_LIMIT) : 0.0;
            }
        }

        return result;
    }

    private const string HEADER = """context.properties = { }
context.spa-libs = {
    audio.convert.* = audioconvert/libspa-audioconvert
    support.*       = support/libspa-support
}
context.modules = [
    { name = libpipewire-module-rt args = { nice.level = -11 } flags = [ ifexists nofail ] }
    { name = libpipewire-module-protocol-native }
    { name = libpipewire-module-client-node }
    { name = libpipewire-module-adapter }
""";

    /* A sink that applies the equalizer and, with @night, a compressor that evens out loud and quiet, then plays on
     * @target. Null if a name is not safe. @strength: 0 to 100, how hard the compressor works. */
    public string? output_chain (string target, string virtual_name, string description, double[] gains, bool night,
                                 int strength, bool have_compressor) {
        if (!is_safe_name (target) || !is_safe_name (virtual_name)) {
            return null;
        }

        var graph = new StringBuilder ();
        var links = new StringBuilder ();
        string[] ins = {};
        string[] outs = {};
        var clean = clean_gains (gains);
        foreach (var side in new string[] { "L", "R" }) {
            string? previous = null;
            for (int band = 0; band < 10; band++) {
                var name = "eq%s%d".printf (side, band);
                graph.append ("""                    { type = builtin name = %s label = bq_peaking control = { Freq = %g Q = 1.0 Gain = %.1f } }
""".printf (name, EQ_FREQUENCIES[band], clean[band]));
                if (previous != null) {
                    links.append ("                    { output = \"%s:Out\" input = \"%s:In\" }\n".printf (previous, name));
                } else {
                    ins += "%s:In".printf (name);
                }

                previous = name;
            }

            if (night && have_compressor) {
                var name = "comp" + side;
                // A stronger setting lowers the level where it starts to press down and raises the ratio
                var threshold = -12.0 - strength.clamp (0, 100) * 0.3;
                var ratio = 2.0 + strength.clamp (0, 100) * 0.08;
                var makeup = strength.clamp (0, 100) * 0.12;
                graph.append ("""                    { type = ladspa name = %s plugin = %s label = sc4m control = { "RMS/peak" = 0.0 "Attack time (ms)" = 10.0 "Release time (ms)" = 300.0 "Threshold level (dB)" = %.1f "Ratio (1:n)" = %.1f "Knee radius (dB)" = 4.0 "Makeup gain (dB)" = %.1f } }
""".printf (name, COMPRESSOR_PLUGIN, threshold, ratio, makeup));
                links.append ("                    { output = \"%s:Out\" input = \"%s:Input\" }\n".printf (previous, name));
                outs += "%s:Output".printf (name);
            } else {
                outs += "%s:Out".printf (previous);
            }
        }

        return HEADER + """    { name = libpipewire-module-filter-chain
        args = {
            node.description = "%s"
            media.name = "%s"
            filter.graph = {
                nodes = [
%s                ]
                links = [
%s                ]
                inputs = [ "%s" "%s" ]
                outputs = [ "%s" "%s" ]
            }
            audio.channels = 2
            audio.position = [ FL FR ]
            capture.props = { node.name = "%s" media.class = Audio/Sink }
            playback.props = { node.name = "%s.out" node.passive = true target.object = "%s" }
        }
    }
]
""".printf (text_value (description), text_value (description), graph.str, links.str, ins[0], ins[1], outs[0], outs[1],
            virtual_name, virtual_name, target);
    }

    /* A microphone with background noise and echo taken out, offered as a new input. Null if a name is not safe. */
    public string? microphone_chain (string source, string virtual_name, string description) {
        if (!is_safe_name (source) || !is_safe_name (virtual_name)) {
            return null;
        }

        return HEADER + """    { name = libpipewire-module-echo-cancel
        args = {
            library.name = aec/libspa-aec-webrtc
            node.latency = 1024/48000
            monitor.mode = false
            capture.props = { node.name = "%s.capture" target.object = "%s" node.passive = true }
            source.props = { node.name = "%s" node.description = "%s" media.class = Audio/Source }
            sink.props = { node.name = "%s.echo" node.description = "Echo reference" media.class = Audio/Sink }
            playback.props = { node.name = "%s.playback" node.passive = true }
            aec.args = {
                webrtc.gain_control = true
                webrtc.noise_suppression = true
                webrtc.high_pass_filter = true
                webrtc.extended_filter = true
            }
        }
    }
]
""".printf (virtual_name, source, virtual_name, text_value (description), virtual_name, virtual_name);
    }

    /* Arguments for module-combine-sink: one output that plays on all of @sinks. Null if fewer than two or unsafe. */
    public string? combined_sink (string[] sinks, string name, string description) {
        if (sinks.length < 2 || !is_safe_name (name)) {
            return null;
        }

        foreach (var sink in sinks) {
            if (!is_safe_name (sink) || sink.contains (",")) {
                return null;
            }
        }

        return "sink_name=%s slaves=%s sink_properties=device.description=\"%s\"".printf (
            name, string.joinv (",", sinks), text_value (description));
    }

    /* A rule says: while this is so, play on that output. "when": "device" (an output whose name has the text is there),
     * "port" (an output's active connector has the text, such as "headphones") or "network" (the connection of that
     * name is in use). "sink" is the output to use. Which rules hold now; a rule that cannot be used does not. */
    public bool[] rule_states (Json.Array rules, string[] sink_names, string[] ports, string network) {
        var states = new bool[rules.get_length ()];
        uint i = 0;
        foreach (var element in rules.get_elements ()) {
            states[i++] = false;
            if (element.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }

            var rule = element.get_object ();
            var kind = rule.get_string_member_with_default ("when", "");
            var text = rule.get_string_member_with_default ("text", "").down ();
            var target = rule.get_string_member_with_default ("sink", "");
            if (text == "" || !is_safe_name (target) || !(target in sink_names)) {
                continue;
            }

            bool hit = false;
            if (kind == "device") {
                foreach (var name in sink_names) {
                    hit = hit || name.down ().contains (text);
                }
            } else if (kind == "port") {
                foreach (var port in ports) {
                    hit = hit || port.down ().contains (text);
                }
            } else if (kind == "network") {
                hit = network.down () == text;
            }

            states[i - 1] = hit;
        }

        return states;
    }
}
