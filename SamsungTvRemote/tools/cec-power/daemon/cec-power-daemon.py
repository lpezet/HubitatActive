#!/usr/bin/env python3
"""
cec-power-daemon — hold the TV's power state from HDMI-CEC broadcasts and serve it
over HTTP, so a Hubitat driver can ask a question port 8001 cannot answer honestly.

WHY THIS EXISTS

    The 2018 Samsung NU8000 has no usable power signal over the network.  Port 8001
    answers again ~25 s after a power-off and keeps answering for another ~100 s while
    the TV is genuinely off -- the "ghost window" -- so any driver polling it reports
    switch=on for a TV that has been off for two minutes.

    CEC solves it, but only through broadcasts.  GIVE_DEVICE_POWER_STATUS on this TV
    returns "standby" unconditionally, on or off:  a stuck bit, useless.  What IS
    reliable is that the TV BROADCASTS STANDBY (0x36) at the instant the remote is
    pressed, and announces itself with ACTIVE_SOURCE (0x82) plus an interrogation
    burst when it comes back on.  Measured over three power cycles, STANDBY arrives
    ~2 s BEFORE port 8001 even stops answering.

    Broadcasts cannot be polled for, only listened to.  So belief has to be HELD --
    which is what this daemon does -- and a listener that starts cold genuinely does
    not know the TV's state until the next broadcast.  That is reported as "unknown"
    rather than guessed.  See ../README.md for the contract.

USAGE

    sudo ./cec-power-daemon.py [--device /dev/cec0] [--port 8099] [--bind 0.0.0.0]

    Needs v4l-utils (cec-ctl) and read/write on the CEC device.  Python 3.7+, stdlib
    only -- no pip install, deliberately, so it runs on a stock Raspberry Pi OS.
"""

import argparse
import json
import re
import signal
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

#	Messages FROM the TV (logical address 0).  Our own transmits and other devices'
#	chatter carry no power meaning and are ignored.
RE_FROM_TV = re.compile(r"Received from TV\b.*?:\s*([A-Z_]+)\s*\((0x[0-9a-f]+)\)")
RE_STATE_CHANGE = re.compile(r"State Change: PA: ([0-9a-f.]+)")

#	Any message from the TV means it is awake enough to talk, so "on" is the default
#	reading and STANDBY is the single exception.  That is deliberately more robust
#	than whitelisting ACTIVE_SOURCE:  on a real turn-on the TV's interrogation burst
#	(GIVE_DEVICE_VENDOR_ID, GIVE_OSD_NAME, GET_CEC_VERSION...) arrives ~1.4 s before
#	ACTIVE_SOURCE does, and it is just as conclusive.
STANDBY = "STANDBY"


class PowerState:
	"""Belief about the TV, plus enough provenance for a client to judge it."""

	def __init__(self):
		self._lock = threading.Lock()
		self._power = "unknown"
		self._since = None			# epoch seconds of the last CHANGE
		self._last_event = None			# opcode name that last moved belief
		self._last_event_at = None		# epoch seconds of the last CEC message
		self._started = time.time()
		self._events = 0			# total messages seen from the TV
		self._listener_ok = False

	def observe(self, opcode_name):
		new = "off" if opcode_name == STANDBY else "on"
		now = time.time()
		with self._lock:
			self._events += 1
			self._last_event_at = now
			#	Repeat STANDBYs are expected -- the TV sends them at T+0, sometimes
			#	again at T+15 s, and a final pair at T+126..139 s.  Idempotent by
			#	construction:  only a CHANGE moves "since".
			if new != self._power:
				self._power = new
				self._since = now
				self._last_event = opcode_name

	def set_listener(self, ok):
		with self._lock:
			self._listener_ok = ok

	def snapshot(self):
		with self._lock:
			now = time.time()
			return {
				"power": self._power,
				"since": int(self._since) if self._since else None,
				"heldFor": int(now - self._since) if self._since else None,
				"lastEvent": self._last_event,
				"lastEventAge": int(now - self._last_event_at) if self._last_event_at else None,
				"uptime": int(now - self._started),
				"events": self._events,
				"listener": "up" if self._listener_ok else "down",
			}


class Listener(threading.Thread):
	"""Run `cec-ctl -M` forever, feeding messages into PowerState."""

	daemon = True

	def __init__(self, state, device):
		super().__init__(name="cec-listener")
		self.state = state
		self.device = device
		self._stop = threading.Event()

	def stop(self):
		self._stop.set()

	def _configure(self):
		#	Claim a logical address as a playback device.  Sends no power commands --
		#	no Image View On, no Active Source -- so it will not wake the TV.
		subprocess.run(["cec-ctl", "-d", self.device, "--playback"],
			       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)

	def run(self):
		backoff = 1
		while not self._stop.is_set():
			self._configure()
			try:
				#	-u/line buffered: without it cec-ctl block-buffers into the
				#	pipe and events arrive in bursts, minutes late.
				proc = subprocess.Popen(
					["stdbuf", "-oL", "cec-ctl", "-d", self.device, "-M"],
					stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
					text=True, bufsize=1)
			except FileNotFoundError as exc:
				log("cannot start cec-ctl: %s" % exc)
				self.state.set_listener(False)
				time.sleep(min(backoff, 60))
				backoff = min(backoff * 2, 60)
				continue

			self.state.set_listener(True)
			backoff = 1
			log("listening on %s" % self.device)

			for line in proc.stdout:
				if self._stop.is_set():
					break
				match = RE_FROM_TV.search(line)
				if match:
					name, opcode = match.group(1), match.group(2)
					self.state.observe(name)
					log("TV -> %s (%s)  belief=%s"
					    % (name, opcode, self.state.snapshot()["power"]))
					continue
				sc = RE_STATE_CHANGE.search(line)
				if sc:
					#	HDMI hotplug blips on BOTH power-on and power-off, so it
					#	never sets belief.  Logged because it timestamps them.
					log("hpd  -> PA %s" % sc.group(1))

			proc.kill()
			self.state.set_listener(False)
			if not self._stop.is_set():
				log("cec-ctl exited; restarting in %ds" % backoff)
				time.sleep(backoff)
				backoff = min(backoff * 2, 60)


class Handler(BaseHTTPRequestHandler):
	state = None			# injected below

	def do_GET(self):
		path = self.path.split("?")[0].rstrip("/") or "/"
		if path in ("/power", "/"):
			self._json(200, self.state.snapshot())
		elif path == "/healthz":
			snap = self.state.snapshot()
			#	The listener being down is the failure that matters:  belief goes
			#	stale silently otherwise, which is the whole class of bug this
			#	daemon exists to avoid.
			self._json(200 if snap["listener"] == "up" else 503, snap)
		else:
			self._json(404, {"error": "not found", "try": ["/power", "/healthz"]})

	def _json(self, code, payload):
		body = (json.dumps(payload, indent=2) + "\n").encode()
		self.send_response(code)
		self.send_header("Content-Type", "application/json")
		self.send_header("Content-Length", str(len(body)))
		self.send_header("Cache-Control", "no-store")
		self.end_headers()
		self.wfile.write(body)

	def log_message(self, fmt, *args):
		pass			# the access log is noise; we log events instead


def log(msg):
	sys.stderr.write("%s %s\n" % (time.strftime("%Y-%m-%d %H:%M:%S"), msg))
	sys.stderr.flush()


def main():
	ap = argparse.ArgumentParser(description="Serve TV power state from HDMI-CEC broadcasts.")
	ap.add_argument("--device", default="/dev/cec0", help="CEC device (default /dev/cec0)")
	ap.add_argument("--port", type=int, default=8099, help="HTTP port (default 8099)")
	ap.add_argument("--bind", default="0.0.0.0", help="bind address (default all)")
	args = ap.parse_args()

	state = PowerState()
	listener = Listener(state, args.device)
	listener.start()

	Handler.state = state
	server = ThreadingHTTPServer((args.bind, args.port), Handler)

	def shutdown(signum, frame):
		log("shutting down")
		listener.stop()
		threading.Thread(target=server.shutdown, daemon=True).start()

	signal.signal(signal.SIGTERM, shutdown)
	signal.signal(signal.SIGINT, shutdown)

	log("serving http://%s:%d/power" % (args.bind, args.port))
	server.serve_forever()


if __name__ == "__main__":
	main()
