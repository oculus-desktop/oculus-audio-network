/*
 * Copyright 2026 Oculus Desktop Project
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

using AudioNetwork;

/* Which music player is followed, and what it says */

private async void now (Mpris mpris, string title) {
    yield Support.until (() => {
        var track = mpris.playing_now ();
        return title == "" ? track == null : track != null && track.title == title;
    }, "playing \"%s\"".printf (title));
}

private Mpris.Hint hint (uint pid, string name, string binary, string app_id) {
    var hint = new Mpris.Hint ();
    hint.pid = pid;
    hint.name = name;
    hint.binary = binary;
    hint.app_id = app_id;
    return hint;
}

private async void mpris_test () {
    yield Support.add_player ("alpha", "Alpha Player", "org.example.alpha");
    yield Support.player ("alpha", "Playing", "First", "Ann;Bob", "Album", "https://example.invalid/a.png");

    var mpris = new Mpris (Support.bus ());
    var changes = new GenericArray<string> ();
    mpris.track_changed.connect ((track) => changes.add (track.title));
    mpris.following = true;
    yield mpris.watch ();
    yield now (mpris, "First");
    var track = mpris.playing_now ();
    assert_cmpstr (track.artist, CompareOperator.EQ, "Ann, Bob");
    assert_cmpstr (track.album, CompareOperator.EQ, "Album");
    assert_cmpstr (track.id, CompareOperator.EQ, "/track");
    assert_cmpstr (track.art_url, CompareOperator.EQ, "https://example.invalid/a.png");
    mpris.refresh ();
    assert_cmpstr (mpris.current.title, CompareOperator.EQ, "First");

    // A player that comes later and starts later wins while nothing says otherwise
    yield Support.add_player ("beta", "Beta", "beta");
    yield Support.player ("beta", "Playing", "Second", "=Solo");
    yield now (mpris, "Second");
    assert_cmpstr (mpris.playing_now ().artist, CompareOperator.EQ, "Solo");
    yield Support.until (() => changes.length >= 2 && changes[changes.length - 1] == "Second", "told of the new song");

    // What plays to the cast output decides: by name, by program, by the desktop's id
    mpris.use_hints ({ hint (0, "alpha player", "", "") });
    yield now (mpris, "First");
    mpris.use_hints ({ hint (0, "", "beta", "") });
    yield now (mpris, "Second");
    mpris.use_hints ({ hint (0, "", "", "alpha") });
    yield now (mpris, "First");
    mpris.use_hints ({ hint (0, "", "", "com.other.beta") });
    yield now (mpris, "Second");
    // The bus name of the player starts with the program's name
    mpris.use_hints ({ hint (0, "", "alph", "") });
    yield now (mpris, "First");
    mpris.use_hints ({});

    // A song with no title is nothing to show; a paused player is not heard
    yield Support.player ("beta", "Playing", "");
    yield now (mpris, "First");
    yield Support.until (() => mpris.current.title == "First", "announced again");
    yield Support.player ("alpha", "Paused", "First");
    yield now (mpris, "");
    yield Support.sleep (300);
    assert_cmpstr (mpris.current.title, CompareOperator.EQ, "First");

    // Not following: the song is noted but not told
    mpris.following = false;
    var told = changes.length;
    yield Support.player ("alpha", "Playing", "Third");
    yield now (mpris, "Third");
    yield Support.until (() => mpris.current.title == "Third", "noted");
    assert_cmpint (changes.length, CompareOperator.EQ, told);

    yield Support.fake ("RemovePlayer", new Variant ("(s)", "alpha"));
    yield now (mpris, "");
}

public void add_mpris_tests () {
    Test.add_func ("/mpris/players", () => Support.run ((done) => {
        mpris_test.begin (() => done ());
    }));
}
