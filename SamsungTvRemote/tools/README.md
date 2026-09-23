# Measurement tools

Built to answer one question — *does the TV's power state have an observable signal that
doesn't lie?* — and to keep answering it on other hardware. See issue #2.

Run in this order on a TV you haven't characterised yet.

## 1. `tv-probe-measure.sh` — what the HTTP probe actually sees

```bash
./tv-probe-measure.sh <tv-ip> [interval] [timeout] [dial_app] [dial_port]
./tv-probe-measure.sh 192.168.1.229 1
```

Polls `http://<ip>:8001/api/v2/` at a fine cadence with the driver's own 6 s timeout, and
classifies each sample by **curl exit code** — `7` refused/no-route, `28` timeout. That
distinction is the point: it separates "the port is closed" from "we learned nothing."

Start it, power the TV off with the remote a minute in, and let it run at least five
minutes past that. Ctrl-C prints a segment summary.

Do **not** try to measure the drop through the Hubitat driver: a 10 s poll grid quantises
a ~25 s window into a couple of samples, which is the very thing being measured.

Pass a DIAL app name to sample `:8080/ws/app/<app>` on the same clock — that answers
whether a running streaming app can tell the ghost from a genuine "on".

## 2. `cec-probe-measure.sh` — is polled CEC power status usable?

```bash
sudo ./cec-probe-measure.sh [interval] [cec_device] [canary_addr]
```

Polls `GIVE_DEVICE_POWER_STATUS` and classifies the reply, distinguishing `standby` from
`nack` (nothing at that address) and `no-reply` (acknowledged but silent). Polls a second
device as a liveness canary so bus problems can't be mistaken for TV silence.

**On the NU8000 this returns `standby` unconditionally** — on, off, and on-with-the-Pi's-
input-active. A stuck bit. Kept because it is what proved that, and because it's the
first thing to check on different hardware: if your TV answers honestly here, the whole
design gets simpler.

## 3. `cec-monitor-measure.sh` — the CEC broadcasts

```bash
sudo ./cec-monitor-measure.sh [cec_device]
```

Watches the bus and tracks belief from what the TV *broadcasts* rather than what it
answers. `STANDBY (0x36)` → off; any other message from address 0 → on. Writes a CSV in
the same clock shape as `tv-probe-measure.sh` so the two can be joined.

This is the one that works. Run it alongside tool 1 through a power-off — the decisive
stretch is the ghost, where the port CSV reads `up` and this one has already read `off`
since the button press.

### Prerequisites

- **Anynet+ (HDMI-CEC) ON** — Settings → General → External Device Manager. With it off
  the TV never joins the bus and every transmit returns `Not Acknowledged`, in both power
  states, even while other devices answer normally.
- `sudo apt install v4l-utils`, and `/dev/cec0` (kernel CEC driver, `vc4-kms-v3d`).
- Pi 4/5: **HDMI0**, the port nearest the USB-C jack. Connected at boot.
- These use `cec-ctl`, never `cec-client` — libCEC defaults to `bActivateSource = 1` and
  powers the TV on when it starts, which would corrupt the measurement.

## Clock alignment

The CEC listener runs on the Pi and the HTTP probe can run anywhere, so the two clocks
usually differ. Don't assume — derive the offset from a known-simultaneous event and
sanity-check it. In `captures/`, the boxes were 6 h apart (local vs UTC) and started 4.8 s
apart, verified against `STANDBY` landing 2.1 s before the port stopped answering.

## `captures/`

Real runs backing the numbers in issue #2. `cec-power/` holds the daemon that turns this
into something the driver can consume.
