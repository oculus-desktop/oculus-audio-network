/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

/* The last minutes of what was encoded to MP3, kept so that a song can be cut out of the sound as it was heard: each
 * song is sent to the device as its own piece, ending on the last whole frame before the next song starts. Nothing here
 * touches the network. Positions count bytes from the first byte ever added. */
public class AudioNetwork.Stream : Object {
    /* About ninety seconds at 192 kbit/s */
    public const int64 KEEP = 24000 * 90;
    public const int BYTES_PER_SECOND = 24000;

    public signal void grew ();

    /* Position of the first byte still kept, and of the end */
    public int64 base_position { get; private set; default = 0; }
    public int64 total { get; private set; default = 0; }
    /* The end of the last whole frame: where a cut can be made now */
    public int64 whole_end { get; private set; default = 0; }

    private ByteArray kept = new ByteArray ();
    /* Where each whole frame starts, ascending, only for frames still kept */
    private Array<int64?> starts = new Array<int64?> ();
    private int64 scan = 0;
    private int64 skip_until = -1;

    private static int[] BITRATES = { 0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0 };
    private static int[] RATES = { 44100, 48000, 32000, 0 };

    public void add (uint8[] data) {
        kept.append (data);
        total += data.length;
        parse ();
        if (kept.len > KEEP) {
            var drop = (int) (kept.len - KEEP);
            kept.remove_range (0, drop);
            base_position += drop;
            int gone = 0;
            while (gone < (int) starts.length && starts.index (gone) < base_position) {
                gone++;
            }

            if (gone > 0) {
                starts.remove_range (0, gone);
            }
        }

        grew ();
    }

    /* The length of the MPEG-1 layer 3 frame whose header begins at @index of what is kept; 0 if it is not one */
    private int frame_length (int index) {
        if (index + 4 > (int) kept.len) {
            return -1;
        }

        var b1 = kept.data[index + 1];
        var b2 = kept.data[index + 2];
        if (kept.data[index] != 0xff || (b1 & 0xfe) != 0xfa) {
            return 0;
        }

        var bitrate = BITRATES[b2 >> 4];
        var rate = RATES[(b2 >> 2) & 3];
        if (bitrate == 0 || rate == 0) {
            return 0;
        }

        return 144 * bitrate * 1000 / rate + ((b2 >> 1) & 1);
    }

    /* Finds frames in what has come in since last time */
    private void parse () {
        while (true) {
            var index = (int) (scan - base_position);
            if (index < 0) {
                // What was being looked at has gone
                scan = base_position;
                index = 0;
            }

            // A tag at the very start is not a frame
            if (scan == 0 && skip_until < 0 && kept.len >= 10) {
                if (kept.data[0] == 'I' && kept.data[1] == 'D' && kept.data[2] == '3') {
                    skip_until = 10 + (((int64) kept.data[6] << 21) | ((int64) kept.data[7] << 14)
                                       | ((int64) kept.data[8] << 7) | kept.data[9]);
                } else {
                    skip_until = 0;
                }
            } else if (scan == 0 && skip_until < 0) {
                return;
            }

            if (scan < skip_until) {
                if (total < skip_until) {
                    return;
                }

                scan = skip_until;
                whole_end = scan;
                continue;
            }

            if (index + 4 > (int) kept.len) {
                return;
            }

            var length = frame_length (index);
            if (length < 0) {
                return;
            }

            if (length == 0) {
                // Not a frame: look for the next one a byte later
                scan++;
                continue;
            }

            if (index + length > (int) kept.len) {
                return;
            }

            starts.append_val (scan);
            scan += length;
            whole_end = scan;
        }
    }

    /* The start of the first frame at or after @position: the nearest place to cut that does not split a frame. Positions
     * at or past the end of the whole frames give the end. */
    public int64 cut_at_or_after (int64 position) {
        if (position >= whole_end) {
            return whole_end;
        }

        for (uint i = 0; i < starts.length; i++) {
            if (starts.index (i) >= position) {
                return starts.index (i);
            }
        }

        return whole_end;
    }

    /* The cut @seconds from @position, earlier if negative, never before @floor */
    public int64 cut_near (int64 position, double seconds, int64 floor) {
        var wanted = position + (int64) (seconds * BYTES_PER_SECOND);
        if (wanted < floor) {
            wanted = floor;
        }

        return cut_at_or_after (wanted < base_position ? base_position : wanted);
    }

    /* Up to @most bytes from @position, not past @limit (-1: no limit) or the last whole frame. Null if there is nothing
     * there yet. A position that has already gone starts at the first byte still kept, which is the live edge for a
     * device that is far behind. */
    public Bytes? read (int64 position, int64 limit, int most) {
        var from = position < base_position ? base_position : position;
        var upto = limit >= 0 && limit < total ? limit : total;
        if (from >= upto) {
            return null;
        }

        var count = (int) int64.min (upto - from, most);
        var offset = (int) (from - base_position);
        return new Bytes (kept.data[offset:offset + count]);
    }

    /* Where a read from @position will really start */
    public int64 start_of (int64 position) {
        return position < base_position ? base_position : position;
    }
}
