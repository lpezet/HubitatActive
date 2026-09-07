# SLWF-08 — CEC power listener on an ESP8266

The ESPHome port of [`../daemon/`](../daemon/). Same belief rule, same purpose: hold the
TV's power state from CEC broadcasts so the Hubitat driver has a power signal that does
not lie. Read [`../README.md`](../README.md) first for *why* — this file is only how.

The board is a [SMLIGHT SLWF-08](https://smlight.tech/en-US/products/slwf-08): an
ESP8266 (ESP-12F) with an HDMI plug and the CEC line on **GPIO14**.

## Read these three first

They are the difference between this working and it quietly lying to you.

**1. Do not power it from the TV's USB port.** This is the board's headline feature and
it is wrong for this job. Samsung TVs cut USB power in standby, so the board would die
at the exact moment it needs to report `off`. The driver would see the listener go
unreachable, hold its last belief (`on`), and mark it stale — which is the ~100 s ghost
bug reappearing somewhere new. **Use a separate always-on USB adapter.**

**2. Anynet+ (HDMI-CEC) must be ON**, under Settings → General → External Device
Manager. With it off the TV never joins the CEC bus and you will see no traffic at all,
in either power state.

**3. Do not add an `api:` block.** ESPHome's native API is Home Assistant only, and the
component *reboots the device* if no client connects within `reboot_timeout` (default
15 min). On a Hubitat setup nothing ever connects, so the stock SMLIGHT config reboots
this board every quarter hour — and every reboot resets belief to `unknown` and uptime
to zero. `slwf-08-cec.yaml` omits `api:` deliberately.

## Flashing

### 1. Install ESPHome

```bash
pip install esphome          # or: docker run --rm -v "$PWD":/config -it ghcr.io/esphome/esphome
esphome version
```

### 2. Create `secrets.yaml` next to the config

```bash
cp secrets.yaml.example secrets.yaml
```

Then fill in the four values. See [`secrets.yaml.example`](secrets.yaml.example) for
what each one is and the constraints that bite: `ap_password` must be 8+ characters or
the build fails, and `ota_password` should be set *before* the first flash, because it
is baked into the running image — lose it and the way back in is USB with the FLH
button. ESPHome resolves `!secret` against a `secrets.yaml` beside the config being
compiled, so it belongs in this directory. The `.gitignore` here keeps it untracked.

### 3. Set the HDMI port

In `slwf-08-cec.yaml`, `cec_physical_address` should match the port the board is in:
HDMI1 = `0x1000`, HDMI2 = `0x2000`, HDMI3 = `0x3000`, HDMI4 = `0x4000`. Listening works
regardless, so this is tidiness rather than a requirement.

### 4. First flash over USB

The board ships with SMLIGHT's ESPHome build. Serial is the reliable first hop, because
OTA depends on the stock image's OTA credentials.

1. Hold the **FLH** button, plug in USB-C, release. That enters the bootloader.
2. On Windows/macOS install **CH9102** USB-serial drivers. Linux generally needs none.
3. Flash:

```bash
esphome run slwf-08-cec.yaml
```

Pick the serial port when prompted. After this first upload, every later change goes
over the air with the same command.

If `esphome run` cannot see the port, `esptool.py --port /dev/ttyUSB0 chip_id` is the
quickest way to tell a driver problem from a bootloader-mode problem.

### 5. Confirm it is listening

Open `http://<board-ip>/` for the live log, then check the two endpoints the driver
actually reads:

```bash
curl http://<board-ip>/text_sensor/tv_power
# {"id":"text_sensor-tv_power","state":"unknown","value":"unknown"}

curl http://<board-ip>/sensor/uptime
# {"id":"sensor-uptime","state":"42 s","value":42.0}
```

`unknown` immediately after boot is correct, not a fault — the board has genuinely not
been told anything yet. Now press the TV remote:

- **Turn the TV off** → `value` becomes `"off"` within a second or two, and the log
  shows `TV -> off (STANDBY)`.
- **Turn it back on** → `value` becomes `"on"`, logged as `TV -> on`.

If both transitions land, the hard part is done. Give the board a **DHCP reservation**
before wiring the driver to it — `cecHost` is an IP, and a lease change becomes a silent
"listener unreachable".

## Pointing the driver at it

On the device page:

| Preference | Value |
| --- | --- |
| HDMI-CEC listener IP | the board's IP |
| HDMI-CEC listener type | `slwf-08` |
| HDMI-CEC listener port | `80` (**not** 8099 — that default is the daemon's) |

Then **Save Preferences**. `tvPowerSource` should read `cec` once the board has heard
anything from the TV, and `cecListener` should read `up`.

## A/B against the Pi before retiring it

Both listeners can watch the same bus at once — CEC is a shared bus and both are passive
about power. Run them side by side and diff them across a few power cycles:

```bash
while :; do
  printf '%s pi=%s esp=%s\n' \
    "$(date +%H:%M:%S)" \
    "$(curl -s http://<pi-ip>:8099/power       | python3 -c 'import sys,json;print(json.load(sys.stdin)["power"])')" \
    "$(curl -s http://<board-ip>/text_sensor/tv_power | python3 -c 'import sys,json;print(json.load(sys.stdin)["value"])')"
  sleep 5
done
```

They should agree on every transition. What to watch for specifically:

- **Turn-on latency.** The daemon sees the TV's interrogation burst ~1.4 s before
  `ACTIVE_SOURCE`. If the board is consistently slower to report `on`, its
  `promiscuous_mode` is not doing its job (see below).
- **The 126–139 s repeat STANDBY.** It must not flip either listener back to `on`.

## How this differs from the daemon

| | daemon | slwf-08 |
| --- | --- | --- |
| Transport | one JSON document at `/power` | one entity per endpoint |
| `listener` field | real — the `cec-ctl` thread can die while HTTP lives | not modelled; CEC and HTTP are one image, so an answered request *is* a live listener |
| `uptime` | in the same document | second request, and only when power is `unknown` |
| `since` / `heldFor` / `events` | served | not served — the driver never read them |

The driver holds the 150 s bootstrap constant for both, so the two implementations are
judged by one number rather than duplicating a measured value into YAML.

## Notes on the config

- **`promiscuous_mode: true` is required, not optional.** Without it the component only
  surfaces messages addressed to this board or broadcast. `STANDBY` is a broadcast so it
  still arrives, but the TV's wake-up interrogation burst is *directed* at individual
  devices — and that burst is the fastest turn-on signal there is. This is the
  equivalent of the daemon's `cec-ctl -M`.
- **It claims logical address `0x05` rather than using `monitor_mode`.** Claiming an
  address makes the TV interrogate this board directly on wake, which guarantees an
  on-signal even with no other CEC device on the bus. Like `cec-ctl --playback`, it
  sends no *Image View On* and no *Active Source*, so it will not wake the TV. Do not
  port `cec-client` behaviour here — libCEC defaults `bActivateSource = 1` and powers
  the TV on at startup.
- **`restore_value: false` on the belief global is deliberate.** Belief must not survive
  a reboot: afterwards the board genuinely has not heard from the TV, and a restored
  `on` would be a confident lie. Mirrors `PowerState.__init__` in the daemon.
- **Trigger order matters.** ESPHome evaluates `on_message` in order, so the `STANDBY`
  filter has to precede the catch-all or it gets swallowed.

Unused here, if you want it later: **GPIO12** is level-shifted for WS2812B, so the same
board can drive a bias light.
