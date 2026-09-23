#!/usr/bin/env bash
#
# cec-probe-measure.sh — poll the TV's HDMI-CEC power status from a Raspberry Pi,
# in the same CSV shape as tv-probe-measure.sh so the two can be joined on elapsed
# time and compared through a single power-off.
#
# The question this exists to answer:  during the ~99 s ghost window, when port 8001
# is answering 200 OK and lying about power, what does CEC say?  If it says
# "standby", CEC is ground truth and settleSecs / downConfirm / turning_off all stop
# being necessary.  If it goes silent, CEC is just a second proxy with the same
# epistemics as the port probe, and the state machine stays.
#
# Run this on the Pi and tv-probe-measure.sh anywhere, started as close together as
# you can manage, then power the TV off with the remote a minute in.
#
# A Samsung that leaves the CEC bus in standby answers nothing at all -- the transmit
# comes back "Not Acknowledged, Max Retries" rather than with a power status.  That is
# still usable evidence, but only if you can tell it apart from a wedged bus or an
# unplugged cable, so this polls a SECOND device as a liveness canary.  On this setup
# that is the Sony BDP-BX350 at logical address 4, which answers from standby.
#
#   TV nack + canary ack  ->  bus is fine, the TV is genuinely gone
#   TV nack + canary nack ->  learned nothing; the bus or cable is the problem
#
# Usage:
#   sudo ./cec-probe-measure.sh [interval_secs] [cec_device] [canary_addr]
#
#   interval defaults to 1, device to /dev/cec0, canary to logical address 4
#   (pass "none" to disable the canary)
#
# Requires v4l-utils (cec-ctl).  Deliberately NOT cec-client:  libCEC defaults to
# bActivateSource=1 and will power the TV ON when it starts, which destroys the very
# measurement being taken.

set -uo pipefail

INTERVAL="${1:-1}"
DEV="${2:-/dev/cec0}"
CANARY="${3:-4}"		# logical address of the liveness canary, or "none"
TV_ADDR=0			# TVs are always logical address 0
REPLY_TIMEOUT=3			# seconds to wait for REPORT_POWER_STATUS
CANARY_EVERY=5			# poll the canary every Nth cycle, to keep bus traffic sane

if [[ ! -e "$DEV" ]]; then
	echo "no CEC device at $DEV" >&2
	echo "  - on Pi 4/5 the kernel CEC driver exposes /dev/cec0 (vc4-kms-v3d)" >&2
	echo "  - HDMI must be connected at boot, and on HDMI0 (nearest USB-C)" >&2
	exit 2
fi
command -v cec-ctl >/dev/null || { echo "cec-ctl not found: apt install v4l-utils" >&2; exit 2; }

#	Claim a logical address as a playback device.  This sends no power commands --
#	no Image View On, no Active Source -- so it will not wake the TV.
cec-ctl -d "$DEV" --playback >/dev/null 2>&1

CSV="cec-probe-$(date +%Y%m%d-%H%M%S).csv"
echo "elapsed_s,state,class,pwr_code,rc,reply_s,canary,detail" > "$CSV"

#	Ask one device for its power status.  Echoes: "<class> <code> <rc>".
#	Classes:  on / standby / to-on / to-standby  -- the device answered
#	          nack      -- nothing at that address acknowledged the transmit
#	          no-reply  -- acknowledged, but never sent REPORT_POWER_STATUS
#	          err(N)    -- cec-ctl itself failed
probe_power() {
	local addr="$1" out rc line pwr code class
	out=$(timeout "$REPLY_TIMEOUT" cec-ctl -d "$DEV" --to "$addr" \
	              --give-device-power-status 2>&1)
	rc=$?
	line=$(grep -m1 'pwr-state' <<< "$out" || true)
	pwr=$(sed -n 's/.*pwr-state: *\([a-z-]*\).*/\1/p' <<< "$line")
	code=$(sed -n 's/.*pwr-state:.*(\(0x[0-9a-f]*\)).*/\1/p' <<< "$line")

	case "$pwr" in
		on|standby|to-on|to-standby) class="$pwr" ;;
		"")	#	No power status came back.  Distinguish "nobody home" from
			#	"acknowledged but silent" -- they mean very different things.
			if grep -q 'Not Acknowledged\|Max Retries' <<< "$out"; then
				class="nack"
			elif [[ $rc -eq 124 ]]; then
				class="no-reply"
			else
				class="err($rc)"
			fi ;;
		*)	class="other($pwr)" ;;
	esac
	printf '%s %s %s' "$class" "${code:-}" "$rc"
}

START=$(date +%s.%N)

seg_state=""; seg_start=0; cycle=0; canary=""; declare -a SEGMENTS=()

close_segment() {		# $1 = boundary elapsed
	[[ -n "$seg_state" ]] && SEGMENTS+=("$seg_state|$seg_start|$1")
}

summary() {
	local now; now=$(echo "$(date +%s.%N) $START" | awk '{printf "%.1f", $1-$2}')
	close_segment "$now"
	echo
	echo "=== segments ==================================================="
	local s
	for s in "${SEGMENTS[@]}"; do
		IFS='|' read -r st a b <<< "$s"
		awk -v st="$st" -v a="$a" -v b="$b" \
		    'BEGIN{printf "  %-10s %8.1fs -> %8.1fs   duration %8.1fs\n", st, a, b, b-a}'
	done
	echo
	echo "Reading this against tv-probe-measure.sh, joined on elapsed_s:"
	echo "  The decisive stretch is the ghost -- where the port CSV reads 'up' but the"
	echo "  TV is really off.  Across it, this CSV should read 'standby' or 'nack'"
	echo "  throughout, with the canary column still answering.  Either one kills the"
	echo "  settling window.  If the class flips back to 'on' during the ghost, CEC is"
	echo "  reporting the network stack too and the adapter will not help."
	echo
	echo "csv: $CSV"
	exit 0
}
trap summary INT TERM

printf 'polling %s -> TV(%d) every %ss.  Ctrl-C for summary.\n\n' "$DEV" "$TV_ADDR" "$INTERVAL"

while :; do
	t=$(echo "$(date +%s.%N) $START" | awk '{printf "%.1f", $1-$2}')
	r0=$(date +%s.%N)

	#	Command substitution, not process substitution:  $? must be cec-ctl's status.
	#	(Same trap that silently invalidated every sample in tv-probe-measure.sh.)
	read -r class code rc <<< "$(probe_power "$TV_ADDR")"
	r1=$(date +%s.%N)
	reply=$(echo "$r1 $r0" | awk '{printf "%.3f", $1-$2}')

	#	Only an explicit "on"/"to-on" from the TV counts as up.  Silence of any kind
	#	is "down" here, but the canary column is what says whether to believe it.
	case "$class" in
		on|to-on)	state="up"   ;;
		*)		state="down" ;;
	esac

	if [[ "$CANARY" != "none" ]] && (( cycle % CANARY_EVERY == 0 )); then
		read -r cclass _ _ <<< "$(probe_power "$CANARY")"
		canary="$cclass"
	fi
	cycle=$(( cycle + 1 ))

	printf '%8ss  %-5s %-12s %-6s rc=%-3s %-7ss canary=%s\n' \
	       "$t" "$state" "$class" "${code:--}" "$rc" "$reply" "${canary:--}"
	printf '%s,%s,%s,%s,%s,%s,%s,\n' \
	       "$t" "$state" "$class" "${code:-}" "$rc" "$reply" "${canary:-}" >> "$CSV"

	if [[ "$state" != "$seg_state" ]]; then
		close_segment "$t"
		seg_state="$state"; seg_start="$t"
	fi

	sleep "$INTERVAL"
done
