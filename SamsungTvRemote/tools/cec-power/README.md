# TV power state over HDMI-CEC

A power signal for the Samsung NU8000 that does not lie, for the `SamsungTVRemote`
Hubitat driver to consume.

## Why

Port 8001 is not a power signal. After a power-off it stops answering for ~25 s, then
**answers again for another ~100 s while the TV is genuinely off** — the ghost window.
Any driver polling it reports `switch=on` for a TV that has been off for two minutes,
which fires every on-side automation in the house.

CEC answers the question truthfully, but only through broadcasts:

| Method | Result on this TV |
| --- | --- |
| `GIVE_DEVICE_POWER_STATUS` poll | **Useless.** Returns `standby` unconditionally, on or off |
| `STANDBY (0x36)` broadcast | **Reliable.** Sent at the instant the remote is pressed |
| `ACTIVE_SOURCE (0x82)` + interrogation burst | **Reliable.** Sent when the TV comes back on |

Measured over three power cycles, `STANDBY` arrives **~2 s before port 8001 even stops
answering**, and stayed correct through the entire 100.5 s ghost. See the issue for the
full captures.

Broadcasts cannot be polled for, only listened to — so something has to hold the state.
That is what this daemon is.

## The contract

Both implementations serve the same thing, so the driver does not care which one answers:

```
GET /power
{
  "power":        "on" | "off" | "unknown",
  "since":        1756400000,   // epoch secs when belief last CHANGED, null if never
  "heldFor":      1830,         // secs in the current belief, null if never
  "lastEvent":    "STANDBY",    // opcode that last moved belief
  "lastEventAge": 12,           // secs since ANY message from the TV
  "uptime":       3600,         // daemon uptime in secs
  "events":       47,           // total messages seen from the TV
  "listener":     "up" | "down"
}

GET /healthz    same body; 200 if listener is up, 503 if not
```

Three fields exist for the cold-start problem and the driver must use them:

- **`power: "unknown"`** is a real value, not an error. A listener that just started has
  genuinely not been told the TV's state, and guessing is how you get the ghost bug back
  in a new place.
- **`uptime`** distinguishes "just restarted" from "watching for hours." Below ~150 s a
  quiet bus proves nothing; above it, silence plus a reachable port 8001 means the TV is
  on. (~139 s is the longest observed gap between a power-off and the TV's final
  broadcast, so anything longer than that with no `STANDBY` cannot be a shutdown.)
- **`listener: "down"`** means belief is frozen and going stale. Treat it as `unknown`
  after a grace period rather than trusting `power`.

## What still goes to the TV

Only the power question moves. The driver keeps talking to the TV for everything else:

| Question | Where |
| --- | --- |
| Is the TV powered on? | **This daemon (CEC)** |
| Can I reach the TV's API right now? | Port 8001, as before |
| Streaming app state | DIAL `:8080/ws/app/<app>`, as before |
| Send keys / launch apps | Websocket `:8002`, as before |
| Turn on | WoL, as before |

Port 8001 is not retired — it is demoted to answering only the question it is competent
to answer. Conflating "powered on" with "API reachable" is the original bug.

## Implementations

### `daemon/` — Linux (Raspberry Pi). Works today.

Python 3.7+, stdlib only, no `pip install`. Needs `v4l-utils` for `cec-ctl`.

```bash
sudo apt install v4l-utils
sudo ./daemon/cec-power-daemon.py --device /dev/cec0 --port 8099
curl localhost:8099/power
```

Then as a service — see the header of `daemon/cec-power-daemon.service`.

Hardware notes, learned the hard way:

- **Anynet+ (HDMI-CEC) must be ON** on the TV, under Settings → General → External
  Device Manager. With it off the TV does not join the CEC bus at all and every
  transmit comes back `Not Acknowledged`, in both power states.
- On a Pi 4/5 use **HDMI0** (nearest the USB-C jack); CEC generally does not work on
  HDMI1. Connect at boot.
- `/dev/cec0` requires the kernel CEC driver (`vc4-kms-v3d`, the Bookworm default).
- Do **not** use `cec-client` here. libCEC defaults to `bActivateSource = 1` and will
  power the TV on when it starts. `cec-ctl --playback` claims a logical address and
  sends no power commands.

### `slwf-08/` — ESPHome. Works.

The [SMLIGHT SLWF-08](https://smlight.tech/en-US/products/slwf-08) is an **ESP8266**, so
this Python daemon cannot run on it — the same belief rule is reimplemented as an
ESPHome config. See [`slwf-08/README.md`](slwf-08/README.md) for flashing and setup.

| | |
| --- | --- |
| CEC pin | **GPIO14** |
| Board | `esp8266: board: esp12e` |
| Component | [`Palakis/esphome-native-hdmi-cec`](https://github.com/Palakis/esphome-native-hdmi-cec) |
| Stock firmware YAML | [`smlight-tech/slwf-08`](https://github.com/smlight-tech/slwf-08) |
| Flashing | USB-C with the FLH button first, OTA after |
| Bonus | GPIO12 level-shifted for WS2812B, if you want a backlight off the same board |

**Transport, as resolved.** ESPHome's `web_server` exposes one endpoint per entity and
cannot serve an arbitrary JSON document, so it serves the same fields as two entities
rather than one `/power`:

```
GET /text_sensor/tv_power  ->  {"id":"...","state":"off","value":"off"}
GET /sensor/uptime         ->  {"id":"...","state":"3600 s","value":3600.0}
```

The driver reads whichever shape the `cecType` preference names (`daemon` or
`slwf-08`), so both implementations stay live and can be A/B'd against the same TV.
`uptime` is only fetched when power is `unknown`, so the common case is a single GET.

Two fields do not survive the move, and neither is missed. `listener` is not modelled:
on the board the CEC component and the web server are one firmware image, so an answered
request *is* a live listener, and there is no "daemon up but listener down" state to
report. `since`/`heldFor`/`events` are dropped because the driver never read them.

The push alternative — the ESP calling out on change via `http_request` instead of being
polled — was **not** taken. It is genuinely better on latency (broadcasts land in ~2 s;
polling waits up to `pollInterval`), but Hubitat *drivers* cannot expose HTTP endpoints,
only Apps can, so it means routing through Maker API with a token baked into the ESP
config. Worth revisiting as a follow-up; not worth it for the initial swap.

The requirement for any such device is that it exposes **raw CEC opcodes**. One that only
surfaces a "TV power" entity derived from `GIVE_DEVICE_POWER_STATUS` will report
`standby` forever on this TV and be worse than useless.

## Measurement tools

`../tv-probe-measure.sh` and `../cec-monitor-measure.sh` produce joinable CSVs on one
clock. They are how the numbers above were established, and how to re-establish them on
different hardware.
