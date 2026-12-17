/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

/* The decisions of the service that need no sound server: who may connect, what to load and how to name it. */
namespace AudioNetwork.Rules {
    public const uint16 PORT = 4713;

    /* Valid IPv4 (a Tailscale address is 100.64.0.0/10) or IPv6 literal; nothing that could carry a module option */
    public bool is_ip (string text) {
        if (text.length == 0 || text.length > 45) {
            return false;
        }

        var address = new InetAddress.from_string (text);
        return address != null && address.to_string () == text.down ();
    }

    /* Online peers that belong to the same user as this computer, from the Tailscale service's Peers JSON */
    public string[] allowed_peers (string peers_json) {
        string[] ips = {};
        Json.Node? root = null;
        try {
            root = Json.from_string (peers_json);
        } catch (Error e) {
            return ips;
        }

        if (root == null || root.get_node_type () != Json.NodeType.ARRAY) {
            return ips;
        }

        foreach (var element in root.get_array ().get_elements ()) {
            if (element.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }

            var peer = element.get_object ();
            var ip = peer.get_string_member_with_default ("ip", "");
            if (peer.get_boolean_member_with_default ("owner", false)
                && peer.get_boolean_member_with_default ("online", false) && is_ip (ip)) {
                ips += ip;
            }
        }

        return ips;
    }

    /* A name that is safe in module arguments: letters, digits and . _ - only */
    public string slug (string text) {
        var builder = new StringBuilder ();
        for (int i = 0; i < text.length && builder.len < 48; i++) {
            var c = text[i];
            bool ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-';
            builder.append_c (ok ? c : '-');
        }

        return builder.str;
    }

    /* The latencies the user can pick, in milliseconds; anything else becomes the middle one */
    public int latency_ms (string choice) {
        switch (choice) {
            case "low": return 40;
            case "high": return 300;
            default: return 100;
        }
    }

    /* Arguments to bring a device of another computer in as a local one. @kind: "source" (listen to a remote input or
     * output monitor) or "sink" (play to a remote output). The remote name is checked: it is passed on as it came. */
    public string? tunnel_module (string kind, string peer_ip, string peer_name, string remote, string latency,
                                  string description, out string local_name) {
        local_name = "";
        if (!is_ip (peer_ip) || remote.length == 0 || remote.length > 256 || !remote.validate ()
            || (kind != "source" && kind != "sink")) {
            return null;
        }

        foreach (var c in remote.data) {
            if (c < 0x21 || c == 0x7f || c == '"' || c == '\'' || c == '\\') {
                return null;
            }
        }

        local_name = "oculus-net.%s.%s".printf (slug (peer_name), slug (remote));
        var shown = description.replace ("\"", "").replace ("'", "").replace ("\\", "");
        var args = "server=tcp:%s:%u %s=%s %s_name=%s latency_msec=%d".printf (
            peer_ip.contains (":") ? "[%s]".printf (peer_ip) : peer_ip, PORT, kind, remote, kind, local_name,
            latency_ms (latency));
        return "%s %s_properties='device.description=\"%s\"'".printf (args, kind, shown);
    }
}
