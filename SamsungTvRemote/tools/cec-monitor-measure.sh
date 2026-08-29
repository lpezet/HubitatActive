#!/usr/bin/env bash
#
# cec-monitor-measure.sh — watch the CEC bus for the TV's power broadcasts and log
# them on the same clock shape as tv-probe-measure.sh, so the two CSVs can be joined.
#
# Polling the TV for power status is useless on the NU8000:  GIVE_DEVICE_POWER_STATUS
# returns "standby" unconditionally, on or off.  The BROADCASTS are reliable:
#
#   STANDBY (0x36)        broadcast by the TV at the instant the remote is pressed,
#                         repeated at ~T+15s and twice more at ~T+139s
#   ACTIVE_SOURCE (0x82)  broadcast when the TV comes back on
#   anything else from 0  the TV is awake and talking, therefore on
#
# So belief is EVENT-DRIVEN, and there is no way to query it.  A listener that starts
# cold does not know the TV's state until the next broadcast arrives, which is exactly
# why belief has to be held rather than asked for.  This script starts at "unknown"
# and says so, rather than guessing.
#
# Usage:
#   sudo ./cec-monitor-measure.sh [cec_device]
#
# Run alongside:  ./tv-probe-measure.sh <tv-ip> 1
# Then join the two CSVs on elapsed_s.  The decisive stretch is the ghost -- where the
# port CSV reads "up" but this one has already said "off" since the button press.

set -uo pipefail

DEV="${1:-/dev/cec0}"

[[ -e "$DEV" ]] || { echo "no CEC device at $DEV" >&2; exit 2; }
command -v cec-ctl >/dev/null || { echo "cec-ctl not found: apt install v4l-utils" >&2; exit 2; }

CSV="cec-monitor-$(date +%Y%m%d-%H%M%S).csv"
echo "elapsed_s,wall,belief,event,opcode,detail" > "$CSV"

START=$(date +%s.%N)
belief="unknown"
declare -a MARKS=()

summary() {
	echo
	echo "=== power events ==============================================="
	local m
	for m in "${MARKS[@]}"; do
		IFS='|' read -r el ev bel <<< "$m"
		printf '  %9ss  %-16s -> %s\n' "$el" "$ev" "$bel"
	done
	echo
	echo "Expected shape of one power-off, from the measured runs:"
	echo "    T+0        STANDBY   <- the button press.  This is the whole point."
	echo "    T+15s      STANDBY   <- repeat"
	echo "    T+139s x2  STANDBY   <- final, and ~139s is also the worst-case port ghost"
	echo
	echo "Joined against tv-probe-measure.sh, the ghost is the stretch where the port"
	echo "CSV reads 'up' and this file has already read 'off' since T+0."
	echo
	echo "csv: $CSV"
	exit 0
}
trap summary INT TERM

printf 'monitoring %s.  Ctrl-C for summary.\n\n' "$DEV"

#	stdbuf -oL:  without it cec-ctl block-buffers into the pipe and the timestamps
#	below become the time the BUFFER flushed, not the time the message arrived.
sudo -n true 2>/dev/null || true
stdbuf -oL cec-ctl -d "$DEV" -M 2>&1 | while IFS= read -r line; do
	el=$(echo "$(date +%s.%N) $START" | awk '{printf "%.1f", $1-$2}')
	wall=$(date '+%H:%M:%S.%3N')

	ev=""; op=""; new=""

	#	Only messages FROM the TV (logical address 0) carry power meaning.  Our own
	#	transmits and the Blu-ray's chatter are noise for this purpose.
	if [[ "$line" == *"Received from TV"* ]]; then
		op=$(sed -n 's/.*(\(0x[0-9a-f]\{2\}\)).*/\1/p' <<< "$line")
		ev=$(sed -n 's/.*: \([A-Z_]*\) (0x[0-9a-f]*).*/\1/p' <<< "$line")
		case "$ev" in
			STANDBY)	new="off" ;;
			#	Any other message from the TV means it is awake enough to talk.
			#	ACTIVE_SOURCE is the explicit turn-on; the GIVE_* interrogation
			#	burst is the TV booting and probing the bus.
			*)		new="on"  ;;
		esac
	elif [[ "$line" == *"State Change"* ]]; then
		ev="HPD"
		op=$(sed -n 's/.*PA: \([0-9a-f.]*\).*/\1/p' <<< "$line")
		#	HPD blips on BOTH power-on and power-off, so it never sets belief.
		#	Logged because it timestamps the TV's HDMI transitions.
	fi

	if [[ -n "$new" && "$new" != "$belief" ]]; then
		belief="$new"
		MARKS+=("$el|$ev|$belief")
		printf '\033[1m%9ss  %-12s  %-16s %-6s -> %s\033[0m\n' \
		       "$el" "$wall" "$ev" "$op" "$belief"
	elif [[ -n "$ev" ]]; then
		printf '%9ss  %-12s  %-16s %s\n' "$el" "$wall" "$ev" "$op"
	fi

	[[ -n "$ev" ]] && printf '%s,%s,%s,%s,%s,\n' "$el" "$wall" "$belief" "$ev" "$op" >> "$CSV"
done
