/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

/* Lets chosen devices reach this computer's sound system. PipeWire's PulseAudio server cannot limit who connects over
 * the network (it ignores address lists and cookies), so it never listens on the network at all: this listens on one
 * address, checks who is asking against the list, and only then joins the connection to the sound system's own socket. */
public class AudioNetwork.Proxy : Object {
    /* More than this at once is refused, so one device cannot use up the computer */
    private const int MAX_CONNECTIONS = 16;

    public string address { get; construct; }
    public uint16 port { get; construct; }
    /* Where the sound system listens, for this user only */
    public string socket_path { get; construct; }

    private SocketService? service;
    private string[] allowed = {};
    private int open_count = 0;

    public Proxy (string address, uint16 port, string socket_path) {
        Object (address: address, port: port, socket_path: socket_path);
    }

    /* The addresses that may connect; applies at once, also to a connection being set up */
    public void allow (string[] addresses) {
        allowed = addresses;
    }

    public bool is_allowed (string remote) {
        return remote in allowed;
    }

    public bool start () throws Error {
        service = new SocketService ();
        service.add_address (new InetSocketAddress.from_string (address, port), SocketType.STREAM, SocketProtocol.TCP, null,
                             null);
        service.incoming.connect ((connection) => {
            handle.begin (connection);
            return true;
        });
        service.start ();
        return true;
    }

    public void stop () {
        if (service != null) {
            service.stop ();
            service.close ();
            service = null;
        }
    }

    private async void handle (SocketConnection connection) {
        string remote = "";
        try {
            remote = ((InetSocketAddress) connection.get_remote_address ()).address.to_string ();
        } catch (Error e) {
            debug ("Who is it: %s", e.message);
        }

        if (!is_allowed (remote) || open_count >= MAX_CONNECTIONS) {
            debug ("Refused %s", remote);
            try {
                connection.close ();
            } catch (Error e) {
                debug ("Closing: %s", e.message);
            }

            return;
        }

        open_count++;
        try {
            var upstream = yield new SocketClient ().connect_async (new UnixSocketAddress (socket_path));
            yield connection.splice_async (upstream, IOStreamSpliceFlags.CLOSE_STREAM1 | IOStreamSpliceFlags.CLOSE_STREAM2,
                                           Priority.DEFAULT, null);
        } catch (Error e) {
            debug ("Joining %s: %s", remote, e.message);
        }

        open_count--;
    }
}
