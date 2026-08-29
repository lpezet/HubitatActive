#!/usr/bin/env bash
#
# tv-probe-measure.sh — sample the Samsung TV power probe the way the driver does,
# but fine enough to actually see what the driver misses.
#
# Answers the two measurements in samsung-tv-power-fsm-spec.md §7.4:
#
#   1. How long is the initial port drop after a power-off?  Run at a 1 s cadence,
#      power the TV off with the remote mid-run, and read the "drop" segment from
#      the summary.  This CANNOT be measured through the driver: a 10 s poll grid
#      quantises an ~8 s window into "one sample or none", which is the problem
#      being measured.
#
#   2. Does a powered-off TV refuse the connection or time out?  curl's exit code
#      separates them — 7 = connect failed (refused / no route), 28 = timeout —
#      and that is exactly the distinction §5.5's error-classification table needs.
#      If a settled-off TV reports "refused", the table is implementable and the
#      dropped-poll exposure closes.  If it reports "timeout", it is NOT, because
#      ignoring timeouts would make "off" undetectable forever.
#
#   3. Does DIAL tell the ghost apart from a genuine "on"?  The ghost is a network
#      stack restart, so a streaming app reporting <state>running is evidence the
#      ghost cannot fake.  Pass a DIAL app name to sample :8080/ws/app/<app> on the
#      same clock as the power probe.  If "running" holds through the ghost, DIAL is
#      useless here; if it drops the moment the TV goes off and stays down through
#      the ghost, it is a second evidence channel that can break the settling window
#      early (spec 6).
#
# Usage:
#   ./tv-probe-measure.sh <tv-ip> [interval_secs] [timeout_secs] [dial_app] [dial_port]
#
#   interval defaults to 1 (fine enough to time the drop)
#   timeout  defaults to 6, matching onPoll()'s asynchttpGet timeout
#   dial_app is a name from the driver's movieApps setting, e.g. Netflix.  Omit to
#            skip DIAL sampling entirely and keep the original behaviour.
#
# Writes a CSV alongside the live output.  Ctrl-C to stop and print the summary.

set -uo pipefail

IP="${1:-}"
INTERVAL="${2:-1}"
TIMEOUT="${3:-6}"
DIAL_APP="${4:-}"
DIAL_PORT="${5:-8080}"

if [[ -z "$IP" ]]; then
	echo "usage: $0 <tv-ip> [interval_secs] [timeout_secs]" >&2
	exit 2
fi

URL="http://${IP}:8001/api/v2/"
DIAL_URL="http://${IP}:${DIAL_PORT}/ws/app/${DIAL_APP}"

#	Sample the DIAL endpoint the way dialParse() reads it:  200 plus the literal
#	"<state>running" substring.  Anything else is not a running app.
probe_dial() {
	local body rc
	body=$(curl -sS -m "$TIMEOUT" "$DIAL_URL" 2>/dev/null); rc=$?
	if [[ $rc -ne 0 ]]; then echo "nc"
	elif grep -q "<state>running" <<< "$body"; then echo "running"
	elif grep -q "<state>" <<< "$body"; then
		sed -n 's/.*<state>\([a-z]*\)<.*/\1/p' <<< "$body" | head -1
	else echo "noapp"
	fi
}
CSV="tv-probe-$(date +%Y%m%d-%H%M%S).csv"
START=$(date +%s.%N)

echo "probing ${URL}  every ${INTERVAL}s  timeout ${TIMEOUT}s"
echo "writing ${CSV}   — power the TV off mid-run, Ctrl-C when the ghost has ended"
echo
printf '%-9s  %-7s  %-9s  %-7s  %-8s %s\n' ELAPSED STATE CLASS HTTP DIAL DETAIL
echo "elapsed_s,state,class,http_code,curl_exit,time_total_s,dial,detail" > "$CSV"

# Parallel arrays of segment boundaries, filled as state changes.
seg_state=(); seg_start=(); seg_end=()
last_state=""

summarise() {
	# Close the final segment.
	if [[ -n "$last_state" ]]; then
		seg_end[${#seg_end[@]}]=$(elapsed)
	fi
	echo
	echo "=== segments ==================================================="
	local i dur
	for (( i = 0; i < ${#seg_state[@]}; i++ )); do
		dur=$(awk -v a="${seg_start[$i]}" -v b="${seg_end[$i]}" 'BEGIN{printf "%.1f", b-a}')
		printf '  %-5s  %8.1fs → %8.1fs   duration %7ss\n' \
			"${seg_state[$i]}" "${seg_start[$i]}" "${seg_end[$i]}" "$dur"
	done
	echo
	echo "Reading this for spec §7.4:"
	echo "  measurement 1 — the FIRST 'down' segment after you pressed the remote is the"
	echo "                  initial port drop.  The 'up' segment following it is the ghost."
	echo "  measurement 2 — the 'class' column while the TV is settled off decides whether"
	echo "                  §5.5's error branching is safe.  'refused' = yes, 'timeout' = no."
	if [[ -n "$DIAL_APP" ]]; then
	echo "  measurement 3 — the 'dial' column across the ghost 'up' segment.  If it reads"
	echo "                  'running' there too, DIAL cannot tell the ghost from a real on."
	echo "                  If it goes 'nc'/'stopped' at power-off and stays down through"
	echo "                  the ghost, it is a usable second evidence channel."
	fi
	echo
	echo "csv: ${CSV}"
}
trap 'summarise; exit 0' INT TERM

elapsed() { awk -v a="$START" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b-a}'; }

while true; do
	now=$(date +%s.%N)
	el=$(awk -v a="$START" -v b="$now" 'BEGIN{printf "%.1f", b-a}')

	err=$(mktemp)
	# Command substitution, NOT process substitution:  $? must be curl's exit code,
	# which is the entire point of this script.  A `read < <(curl ...)` would give
	# read's status instead and silently classify everything as "ok".
	out=$(curl -sS -o /dev/null -m "$TIMEOUT" \
		-w '%{http_code} %{time_total}' "$URL" 2>"$err")
	rc=$?
	read -r http ttot <<< "$out"
	detail=$(tr -d '\r\n' < "$err" | sed 's/,/;/g'); rm -f "$err"
	: "${http:=000}" "${ttot:=0}"

	# curl exit codes are the whole point of this script — 7 and 28 are the two
	# failure modes §5.5 needs told apart.
	case "$rc" in
		0)  class="ok";       state="up"   ;;
		7)  class="refused";  state="down" ;;   # connection refused OR no route
		28) class="timeout";  state="down" ;;   # read/connect timed out
		6)  class="dns";      state="down" ;;
		*)  class="other($rc)"; state="down" ;;
	esac
	# A 200 with a body is what the driver calls "up"; anything else is "down".
	[[ "$rc" == 0 && "$http" != "200" ]] && { state="down"; class="http$http"; }

	#	Sampled on the same clock so the ghost stretch can be read across both columns.
	dial="-"
	[[ -n "$DIAL_APP" ]] && dial=$(probe_dial)

	if [[ "$state" != "$last_state" ]]; then
		[[ -n "$last_state" ]] && seg_end[${#seg_end[@]}]="$el"
		seg_state[${#seg_state[@]}]="$state"
		seg_start[${#seg_start[@]}]="$el"
		last_state="$state"
		printf '%-9s  \033[1m%-7s\033[0m  %-9s  %-7s  %-8s %s\n' "$el" "$state" "$class" "$http" "$dial" "$detail"
	else
		printf '%-9s  %-7s  %-9s  %-7s  %-8s %s\n' "$el" "$state" "$class" "$http" "$dial" "$detail"
	fi
	echo "${el},${state},${class},${http},${rc},${ttot},${dial},${detail}" >> "$CSV"

	sleep "$INTERVAL"
done
