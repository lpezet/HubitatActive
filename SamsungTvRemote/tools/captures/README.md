# Captures

Raw data behind the claims in issue #2. Samsung NU8000 (2018), 2026-08-28, Raspberry Pi
on HDMI0 as the CEC listener. Kept so the numbers can be checked rather than taken on
trust, and as a reference shape for anyone characterising different hardware.

| File | Tool | What it shows |
| --- | --- | --- |
| `tv-probe-20260828-160356.csv` | `tv-probe-measure.sh` | One power-off at 1 s cadence. Initial drop **26.4 s**, ghost **99.4 s**. Establishes the two-phase departure: SYNs black-holed (`exit 28`) for ~6 s, then active refusal (`exit 7`), and after the ghost a 42 s black-hole before `no route to host`. |
| `tv-probe-20260828-235738.csv` | `tv-probe-measure.sh` | Two cycles. Drops **24.4 s** and **24.4 s**, ghost **100.5 s**. Second cycle is a fast off→on inside the window — note the port never shows a second drop, because the TV came back during the ghost. |
| `cec-monitor-20260828-175733.csv` | `cec-monitor-measure.sh` | The same session on the CEC bus. `STANDBY` at the button press, belief `off` through the entire ghost, and **no stray `STANDBY`** after the fast off→on. |

## Joining the two

The last two files are the same session on different clocks: **CEC elapsed = port elapsed
+ 4.8 s**. Derived from `STANDBY` landing 2.1 s before the port stopped answering, not
assumed. Cycle 1 on the port clock:

```
 64.7s   CEC STANDBY x2       -> belief off      the button press
 66.8s   port stops answering                    2.1 s later
 91.2s   port answers again      GHOST BEGINS    port now lying
191.7s   port dies for good      ghost ends, 100.5 s
```

CEC read `off` for all 100.5 s of it.

## Caveats

- **n=3 for the drop** (26.4 / 24.4 / 24.4 s) and **n=2 for the ghost** (99.4 / 100.5 s).
  Tight, but one TV, one evening, one network.
- An earlier ~8 s drop figure came from a coarser hand-run loop and is a sampling
  artifact. It is retired, and mentioned only because it briefly drove a design decision.
- `cec-monitor-measure.sh` writes rows only on events, so "nothing arrived" for the fast
  off→on rests on the listener still running through that window. It was — the port
  capture ran 180 s longer — but the file alone doesn't prove it.
- The `dial` column is `-` throughout; DIAL sampling was added after these were taken.
