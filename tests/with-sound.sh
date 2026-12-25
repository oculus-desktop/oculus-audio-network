#!/bin/sh
# usage: with-sound.sh <test program> [args]
# Runs the test with its own home, runtime folder, sound server and the D-Bus that server uses (the test makes a bus
# of its own), so nothing of this computer's is touched. Skipped (77) where the sound server is not installed.
if [ "$1" != --inside ]; then
    for program in pipewire pipewire-pulse wireplumber dbus-run-session openssl; do
        command -v "$program" >/dev/null || { echo "skipped: no $program"; exit 77; }
    done

    dir=$(mktemp -d /tmp/audionet-test.XXXXXX) || exit 1
    trap 'rm -rf "$dir"' EXIT
    mkdir -m 700 "$dir/home" "$dir/run" "$dir/config" "$dir/state" "$dir/data" "$dir/cache" "$dir/tmp" "$dir/ladspa"
    # No real hardware: the only outputs are the ones the test makes
    mkdir -p "$dir/config/wireplumber/wireplumber.conf.d"
    cat > "$dir/config/wireplumber/wireplumber.conf.d/no-hardware.conf" <<CONF
wireplumber.profiles = {
  main = {
    monitor.alsa = disabled
    monitor.alsa-midi = disabled
    monitor.bluez = disabled
    monitor.bluez-midi = disabled
    monitor.v4l2 = disabled
    monitor.libcamera = disabled
  }
}
CONF
    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=fake-cast -keyout "$dir/key.pem" -out "$dir/cert.pem" \
        2>/dev/null || exit 1

    unset DBUS_SESSION_BUS_ADDRESS DBUS_SYSTEM_BUS_ADDRESS PULSE_SERVER PIPEWIRE_REMOTE PIPEWIRE_RUNTIME_DIR \
        PULSE_RUNTIME_PATH DISPLAY WAYLAND_DISPLAY
    HOME="$dir/home" XDG_RUNTIME_DIR="$dir/run" XDG_CONFIG_HOME="$dir/config" XDG_STATE_HOME="$dir/state" \
        XDG_DATA_HOME="$dir/data" XDG_CACHE_HOME="$dir/cache" TMPDIR="$dir/tmp" TEST_DIR="$dir" \
        LADSPA_PATH="$dir/ladspa" GSETTINGS_BACKEND=memory \
        dbus-run-session -- sh "$0" --inside "$@"
    exit $?
fi

shift
pipewire >"$TEST_DIR/pipewire.log" 2>&1 &
pids=$!
# The others give up if they find no socket yet
tries=0
while [ ! -S "$XDG_RUNTIME_DIR/pipewire-0" ] && [ $tries -lt 100 ]; do
    sleep 0.1
    tries=$((tries + 1))
done
wireplumber >"$TEST_DIR/wireplumber.log" 2>&1 &
pids="$pids $!"
# Started again when a test ends it, to play a sound server restart
(
    while [ ! -e "$TEST_DIR/stopping" ]; do
        pipewire-pulse >>"$TEST_DIR/pipewire-pulse.log" 2>&1 &
        echo $! >"$TEST_DIR/pipewire-pulse.pid"
        wait $!
    done
) &
loop=$!

tries=0
while [ ! -S "$XDG_RUNTIME_DIR/pulse/native" ] && [ $tries -lt 100 ]; do
    sleep 0.1
    tries=$((tries + 1))
done

PATH="$FAKE_BIN:$PATH" "$@"
status=$?
# Only what this script started
: >"$TEST_DIR/stopping"
kill $pids "$(cat "$TEST_DIR/pipewire-pulse.pid")" $loop 2>/dev/null
wait 2>/dev/null
# The servers' own complaints, to explain a failure
[ $status -eq 0 ] || tail -n 20 "$TEST_DIR"/*.log >&2
exit $status
