/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

/* The messages a Chromecast speaks, written and read without a library. Nothing here touches the network. */
namespace AudioNetwork.CastProtocol {
    public const string CONNECTION = "urn:x-cast:com.google.cast.tp.connection";
    public const string HEARTBEAT = "urn:x-cast:com.google.cast.tp.heartbeat";
    public const string RECEIVER = "urn:x-cast:com.google.cast.receiver";
    public const string MEDIA = "urn:x-cast:com.google.cast.media";
    /* The receiver every Chromecast has, that plays a link it is given */
    public const string MEDIA_RECEIVER = "CC1AD845";
    /* No message from a device is read if it claims to be longer than this */
    public const uint MAX_MESSAGE = 256 * 1024;

    public class Message {
        public string source = "";
        public string destination = "";
        public string name_space = "";
        public string payload = "";
    }

    private void write_varint (ByteArray out_bytes, uint64 value) {
        var rest = value;
        while (rest >= 0x80) {
            out_bytes.append ({ (uint8) ((rest & 0x7f) | 0x80) });
            rest >>= 7;
        }

        out_bytes.append ({ (uint8) rest });
    }

    private void write_text (ByteArray out_bytes, uint8 tag, string text) {
        out_bytes.append ({ tag });
        write_varint (out_bytes, text.length);
        out_bytes.append (text.data);
    }

    /* The bytes to send for a message: four bytes of length, then the message itself */
    public uint8[] encode (string source, string destination, string name_space, string payload) {
        var body = new ByteArray ();
        body.append ({ 0x08, 0x00 });
        write_text (body, 0x12, source);
        write_text (body, 0x1a, destination);
        write_text (body, 0x22, name_space);
        body.append ({ 0x28, 0x00 });
        write_text (body, 0x32, payload);

        var framed = new ByteArray ();
        var length = body.len;
        framed.append ({ (uint8) (length >> 24), (uint8) (length >> 16), (uint8) (length >> 8), (uint8) length });
        framed.append (body.data);
        return framed.steal ();
    }

    /* A message from what follows the four bytes of length; null if it is not one */
    public Message? decode (uint8[] data) {
        var message = new Message ();
        int position = 0;
        while (position < data.length) {
            uint64 tag = 0;
            if (!read_varint (data, ref position, out tag)) {
                return null;
            }

            var field = (int) (tag >> 3);
            var kind = (int) (tag & 7);
            if (kind == 0) {
                uint64 ignored;
                if (!read_varint (data, ref position, out ignored)) {
                    return null;
                }
            } else if (kind == 2) {
                uint64 length;
                if (!read_varint (data, ref position, out length) || length > data.length - position) {
                    return null;
                }

                var text = new StringBuilder ();
                for (int i = 0; i < (int) length; i++) {
                    text.append_c ((char) data[position + i]);
                }

                position += (int) length;
                if (!text.str.validate ()) {
                    continue;
                }

                switch (field) {
                    case 2: message.source = text.str; break;
                    case 3: message.destination = text.str; break;
                    case 4: message.name_space = text.str; break;
                    case 6: message.payload = text.str; break;
                    default: break;
                }
            } else {
                return null;
            }
        }

        return message;
    }

    private bool read_varint (uint8[] data, ref int position, out uint64 value) {
        value = 0;
        for (int shift = 0; shift < 64; shift += 7) {
            if (position >= data.length) {
                return false;
            }

            var byte = data[position++];
            value |= ((uint64) (byte & 0x7f)) << shift;
            if ((byte & 0x80) == 0) {
                return true;
            }
        }

        return false;
    }

    /* The name an mDNS record's text parts give a device: "fn=Living Room" */
    public string? text_value (string[] records, string key) {
        var prefix = key + "=";
        foreach (var record in records) {
            if (record.has_prefix (prefix)) {
                var value = record.substring (prefix.length);
                return value.validate () && value.length < 100 ? value : null;
            }
        }

        return null;
    }

    private string quote (string text) {
        var node = new Json.Node (Json.NodeType.VALUE);
        node.set_string (text);
        return Json.to_string (node, false);
    }

    public string connect_payload () {
        return "{\"type\":\"CONNECT\"}";
    }

    public string ping_payload (bool answer) {
        return answer ? "{\"type\":\"PONG\"}" : "{\"type\":\"PING\"}";
    }

    public string launch_payload (int id) {
        return "{\"type\":\"LAUNCH\",\"appId\":\"%s\",\"requestId\":%d}".printf (MEDIA_RECEIVER, id);
    }

    public string stop_payload (string session, int id) {
        return "{\"type\":\"STOP\",\"sessionId\":%s,\"requestId\":%d}".printf (quote (session), id);
    }

    /* Plays @url; @video: it has a picture too. The device is told to expect a stream without an end. */
    public string load_payload (string session, string url, string content_type, string title, int id) {
        return ("{\"type\":\"LOAD\",\"requestId\":%d,\"sessionId\":%s,\"autoplay\":true,\"media\":{\"contentId\":%s,"
                + "\"contentType\":%s,\"streamType\":\"LIVE\",\"metadata\":{\"metadataType\":0,\"title\":%s}}}").printf (
            id, quote (session), quote (url), quote (content_type), quote (title));
    }

    /* The id of the program the device started and the id to talk to it by, from a status message; null if neither */
    public bool app_from_status (string payload, out string session, out string transport) {
        session = "";
        transport = "";
        try {
            var root = Json.from_string (payload).get_object ();
            if (root.get_string_member_with_default ("type", "") != "RECEIVER_STATUS") {
                return false;
            }

            var status = root.get_object_member ("status");
            if (status == null || !status.has_member ("applications")) {
                return false;
            }

            foreach (var element in status.get_array_member ("applications").get_elements ()) {
                var app = element.get_object ();
                if (app.get_string_member_with_default ("appId", "") == MEDIA_RECEIVER) {
                    session = app.get_string_member_with_default ("sessionId", "");
                    transport = app.get_string_member_with_default ("transportId", "");
                    return session != "" && transport != "";
                }
            }
        } catch (Error e) {
            debug ("Status: %s", e.message);
        }

        return false;
    }

    /* One program in the device's queue: a track, with what to show while it plays. @art: a web address the device can
     * fetch the cover from, or "". @live: it is still being made as the device plays it, so it is not to wait for a
     * buffer to fill. */
    public Json.Node queue_item (string url, string title, string artist, string album, string art, int segment, bool live = false) {
        var builder = new Json.Builder ();
        builder.begin_object ();
        builder.set_member_name ("autoplay").add_boolean_value (true);
        builder.set_member_name ("preloadTime").add_int_value (5);
        builder.set_member_name ("customData").begin_object ().set_member_name ("segment").add_int_value (segment).end_object ();
        builder.set_member_name ("media").begin_object ();
        builder.set_member_name ("contentId").add_string_value (url);
        builder.set_member_name ("contentType").add_string_value ("audio/mpeg");
        builder.set_member_name ("streamType").add_string_value (live ? "LIVE" : "BUFFERED");
        builder.set_member_name ("metadata").begin_object ();
        builder.set_member_name ("metadataType").add_int_value (3);
        builder.set_member_name ("title").add_string_value (title);
        if (artist != "") {
            builder.set_member_name ("artist").add_string_value (artist);
        }

        if (album != "") {
            builder.set_member_name ("albumName").add_string_value (album);
        }

        if (art != "") {
            builder.set_member_name ("images").begin_array ().begin_object ();
            builder.set_member_name ("url").add_string_value (art);
            builder.end_object ().end_array ();
        }

        builder.end_object ();
        builder.end_object ();
        builder.end_object ();
        return builder.get_root ();
    }

    private string node_text (Json.Node node) {
        return Json.to_string (node, false);
    }

    /* Starts a queue with one program; the device numbers the programs from 1 in the order it is given them */
    public string queue_load_payload (string session, Json.Node item, int id) {
        return ("{\"type\":\"QUEUE_LOAD\",\"requestId\":%d,\"sessionId\":%s,\"repeatMode\":\"REPEAT_OFF\","
                + "\"startIndex\":0,\"items\":[%s]}").printf (id, quote (session), node_text (item));
    }

    /* Adds a program to the end of a queue that is playing; @media_session comes from the device's status */
    public string queue_insert_payload (int media_session, Json.Node item, int id) {
        return "{\"type\":\"QUEUE_INSERT\",\"requestId\":%d,\"mediaSessionId\":%d,\"items\":[%s]}".printf (
            id, media_session, node_text (item));
    }

    public string get_status_payload (int id) {
        return "{\"type\":\"GET_STATUS\",\"requestId\":%d}".printf (id);
    }

    /* What the device says it is doing */
    public class MediaStatus {
        /* "IDLE", "BUFFERING", "PLAYING" or "PAUSED" */
        public string player_state = "";
        /* When IDLE: "FINISHED", "ERROR", "INTERRUPTED" or "CANCELLED" */
        public string idle_reason = "";
        public int current_item = 0;
        public int media_session = 0;
        public double current_time = 0;
    }

    /* The first state in a status message, or null if it is not one or holds none */
    public MediaStatus? media_status_from (string payload) {
        try {
            var root = Json.from_string (payload).get_object ();
            if (root.get_string_member_with_default ("type", "") != "MEDIA_STATUS" || !root.has_member ("status")) {
                return null;
            }

            var list = root.get_array_member ("status");
            if (list.get_length () == 0) {
                return null;
            }

            var entry = list.get_object_element (0);
            var status = new MediaStatus ();
            status.player_state = entry.get_string_member_with_default ("playerState", "");
            status.idle_reason = entry.get_string_member_with_default ("idleReason", "");
            status.current_item = (int) entry.get_int_member_with_default ("currentItemId", 0);
            status.media_session = (int) entry.get_int_member_with_default ("mediaSessionId", 0);
            status.current_time = entry.get_double_member_with_default ("currentTime", 0);
            return status;
        } catch (Error e) {
            debug ("Media status: %s", e.message);
            return null;
        }
    }

    /* The numbers the device gave the programs we added, from a message about the queue changing */
    public int[] inserted_items (string payload) {
        int[] ids = {};
        try {
            var root = Json.from_string (payload).get_object ();
            if (root.get_string_member_with_default ("type", "") == "QUEUE_CHANGE"
                && root.get_string_member_with_default ("changeType", "") == "INSERT" && root.has_member ("itemIds")) {
                foreach (var element in root.get_array_member ("itemIds").get_elements ()) {
                    ids += (int) element.get_int ();
                }
            }
        } catch (Error e) {
            debug ("Queue change: %s", e.message);
        }

        return ids;
    }

    public string message_type (string payload) {
        try {
            return Json.from_string (payload).get_object ().get_string_member_with_default ("type", "");
        } catch (Error e) {
            return "";
        }
    }
}
