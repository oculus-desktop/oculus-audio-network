# oculus-audio-network

Share audio between your own devices on the tailnet, cast it, and shape how it sounds (see `docs/adr/0027-network-audio.md`). A session service,
`com.oculusdesktop.AudioNetwork1`, shares this computer's audio and brings other devices' audio in as local PipeWire
nodes. The Network tab of Sound settings is its front end.

    meson setup build --prefix=/usr
    ninja -C build
    meson test -C build

Needs libpulse, json-glib and a running `pipewire-pulse`. The service talks to `com.oculusdesktop.tailscale`.
