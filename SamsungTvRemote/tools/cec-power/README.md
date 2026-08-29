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

### `slwf-08/` — ESPHome. Phase 2, not written yet.

The [SMLIGHT SLWF-08](https://smlight.tech/en-US/products/slwf-08) is an **ESP8266**, so
this Python daemon cannot run on it — the same logic has to be reimplemented as an
ESPHome config. Feasibility is confirmed, and the pieces are known:

| | |
| --- | --- |
| CEC pin | **GPIO14** |
| Component | [`Palakis/esphome-native-hdmi-cec`](https://github.com/Palakis/esphome-native-hdmi-cec) (alt: [`johnboiles/esphome-hdmi-cec`](https://github.com/johnboiles/esphome-hdmi-cec)) |
| Stock firmware YAML | [`smlight-tech/slwf-08`](https://github.com/smlight-tech/slwf-08) |
| Flashing | OTA, or USB-C with the FLH button ([web flasher](https://web.esphome.io/), CH9102 drivers) |
| Also supports | [Tasmota HDMI-CEC](https://tasmota.github.io/docs/HDMI_CEC/), GPIO14 |
| Bonus | GPIO12 level-shifted for WS2812B, if you want a backlight off the same board |

The component exposes received messages with filters on source, destination and opcode,
which is exactly what this design needs — the whole belief rule is one trigger:

```yaml
hdmi_cec:
  on_message:
    - source: 0x0          # the TV
      opcode: 0x36         # STANDBY
      then:
        - text_sensor.template.publish:
            id: tv_power
            state: "off"
    - source: 0x0          # any other message from the TV means it is awake
      then:
        - text_sensor.template.publish:
            id: tv_power
            state: "on"
```

Trigger order matters: ESPHome evaluates `on_message` triggers in order, so the STANDBY
filter has to come first or the catch-all swallows it.

**The open Phase 2 question is serving the contract, not reading CEC.** ESPHome's
`web_server` exposes one endpoint per entity (`/text_sensor/tv_power`), not an arbitrary
JSON document, so it cannot serve `/power` as specified without a shim. Two options,
decided when Phase 2 starts:

1. Expose `power`, `uptime` and a listener-health sensor as separate entities and teach
   the driver to read that shape behind the same preference. ESPHome already has built-in
   `uptime` and WiFi sensors, so most of the contract falls out for free.
2. Have the ESP **push** on change via `http_request` instead of being polled — instant,
   but needs a receiving endpoint on the Hubitat side.

Either way nothing about the CEC logic changes, only the transport.

The requirement for any such device is that it exposes **raw CEC opcodes**. One that only
surfaces a "TV power" entity derived from `GIVE_DEVICE_POWER_STATUS` will report
`standby` forever on this TV and be worse than useless.

## Measurement tools

`../tv-probe-measure.sh` and `../cec-monitor-measure.sh` produce joinable CSVs on one
clock. They are how the numbers above were established, and how to re-establish them on
different hardware.
