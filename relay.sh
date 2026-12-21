#!/bin/sh
# Runs the relay in the image, and stops it properly. Godot has no handler for
# SIGTERM and would just die, leaving players to find out 20 s later; so this
# catches it and asks run_relay.gd to stop by creating its --stop-file.
stop_file="${TMPDIR:-/tmp}/relay-stop.$$"
rm -f "$stop_file"
godot --headless --path /relay --script res://run_relay.gd -- "--stop-file=$stop_file" "$@" &
relay=$!
trap 'touch "$stop_file" || kill "$relay"' TERM INT
# A signal interrupts wait, so go on waiting until the relay is really gone.
wait "$relay"
code=$?
while kill -0 "$relay" 2>/dev/null; do
	wait "$relay"
	code=$?
done
[ -e "$stop_file" ] && rm -f "$stop_file" && exit 0
exit "$code"
