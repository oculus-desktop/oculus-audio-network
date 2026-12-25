/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

/* Run by with-sound.sh, one area at a time (-p): everything here talks to private buses and a private sound server */
public int main (string[] args) {
    Test.init (ref args);
    add_link_tests ();
    add_service_tests ();
    add_enhance_tests ();
    add_mpris_tests ();
    add_cast_tests ();
    return Test.run ();
}
