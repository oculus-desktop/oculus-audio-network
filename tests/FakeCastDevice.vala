/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

using AudioNetwork;

/* A Chromecast on the loopback: it speaks TLS, starts the player when asked and notes what it is sent */
public class FakeCastDevice : Object {
    public uint16 port;
    /* Whether it starts the player when asked */
    public bool launches = true;
    public GenericArray<string> received = new GenericArray<string> ();
    private SocketService service = new SocketService ();
    private TlsServerConnection? tls;

    public FakeCastDevice () throws Error {
        var any = new InetSocketAddress.from_string ("127.0.0.1", 0);
        SocketAddress bound;
        service.add_address (any, SocketType.STREAM, SocketProtocol.TCP, null, out bound);
        port = (uint16) ((InetSocketAddress) bound).port;
        var certificate = new TlsCertificate.from_files (Support.test_path ("cert.pem"), Support.test_path ("key.pem"));
        service.incoming.connect ((connection) => {
            serve.begin (connection, certificate);
            return true;
        });
        service.start ();
    }

    private async void serve (SocketConnection connection, TlsCertificate certificate) {
        try {
            var stream = (TlsServerConnection) TlsServerConnection.@new (connection, certificate);
            yield stream.handshake_async ();
            tls = stream;
            while (true) {
                var head = new uint8[4];
                size_t got;
                yield stream.input_stream.read_all_async (head, Priority.DEFAULT, null, out got);
                if (got < 4) {
                    break;
                }

                var body = new uint8[((uint) head[0] << 24) | ((uint) head[1] << 16) | ((uint) head[2] << 8) | head[3]];
                yield stream.input_stream.read_all_async (body, Priority.DEFAULT, null, out got);
                var message = CastProtocol.decode (body);
                received.add (message.payload);
                // A real one answers, which is what keeps the connection from timing out
                if (CastProtocol.message_type (message.payload) == "PING") {
                    send (CastProtocol.HEARTBEAT, "{\"type\":\"PONG\"}");
                }

                if (launches && CastProtocol.message_type (message.payload) == "LAUNCH") {
                    send (CastProtocol.RECEIVER, """{"type":"RECEIVER_STATUS","status":{"applications":[
                        {"appId":"CC1AD845","sessionId":"session-1","transportId":"transport-1"}]}}""");
                }
            }
        } catch (Error e) {
            debug ("Fake device: %s", e.message);
        }
    }

    public void send (string name_space, string payload) {
        try {
            tls.output_stream.write_all (CastProtocol.encode ("receiver-0", "sender-0", name_space, payload), null);
        } catch (Error e) {
            error ("%s", e.message);
        }
    }

    public void status (string state, int item, double time, string reason = "") {
        send (CastProtocol.MEDIA, """{"type":"MEDIA_STATUS","status":[{"mediaSessionId":7,"playerState":"%s",
            "idleReason":"%s","currentItemId":%d,"currentTime":%d}]}""".printf (state, reason, item, (int) time));
    }

    /* The last message of this type, or null */
    public Json.Object? last (string type) {
        for (int i = received.length - 1; i >= 0; i--) {
            if (CastProtocol.message_type (received[i]) == type) {
                return Support.json (received[i]).get_object ();
            }
        }

        return null;
    }

    public int count (string type) {
        int count = 0;
        for (int i = 0; i < received.length; i++) {
            if (CastProtocol.message_type (received[i]) == type) {
                count++;
            }
        }

        return count;
    }

    public async void saw (string type, int times = 1, uint seconds = 10) {
        yield Support.until (() => count (type) >= times, type + " sent", seconds);
    }

    public void hang_up () {
        try {
            tls.close ();
            tls.base_io_stream.close ();
        } catch (Error e) {
            error ("%s", e.message);
        }
    }

    public void stop () {
        service.stop ();
        service.close ();
    }
}
