# TB710FU field checks

These standalone macOS tools compare two samples or two conversion routines.
They do not install a service, change a setting, or start a camera or microphone.
Keep local captures out of source control.

## Build and verify

Use Apple Silicon, Xcode, Python 3.11 or later and a checkout containing
`1c96a1597146200de30bc6d6c9feb02e5b18872f`, the pinned RAW10 and Iris reference.
Choose a new or empty output directory.

```sh
python3 -B scripts/build-tb710fu-field.py build/field
cd build/field
shasum -a 256 -c SHA256SUMS
./tb710fu-check --self-test
./tb710fu-compare --self-test
./tb710fu-target --self-test
```

The builder signs and verifies each arm64 binary locally. Check the revision,
tree, tracked changes, compiler and flags in `build.json`. Keep the directory
structure and verify the checksums again after transfer. The checksums cover
the tools, documentation and build manifest. Self-tests use synthetic inputs.

## Same-boot measurements

```sh
./tb710fu-check > before.json
# Perform one operation, then allow at least one second between samples.
./tb710fu-check > after.json
./tb710fu-compare --delta before.json after.json
```

The comparator needs board evidence in both samples, matching kernel and boot
UUIDs and increasing timestamps. It emits only listed counter differences.
A reset, missing field, changed display generation or changed H4 session can
invalidate individual counters. Missing optional DP or AWDL fields carry no
evidence about external display or transfer success. Display names never
supply counters. HID enumeration alone cannot establish delivery to a window.

For power use `./tb710fu-check --power` or `./tb710fu-check --power-watch 60`.
The latter prints changes for up to the requested number of seconds (1–3600).
Inspect the power cycle, external connection, UCSI role, charge phase,
charging flag, driver capacity and system percentage separately. An accepted
notification send, a firmware reply and an observed event are separate stages.
Compare `pdRequestMw`, `usbInputMw`, `currentMaxMa` and signed `batteryNetMw`.
A current limit cannot establish input current. When USB input is below
positive battery power the tool preserves the readings and flags the mismatch.
A request or a registry reading cannot verify the protocol on a cable.

## Paired media runs

```sh
./tb710fu-compare --bench > comparison.json
./libexec/iris-copy-paired --control
./libexec/iris-copy-paired --balanced
```

The benchmark checks synthetic RAW10 and Iris conversions before comparing
timings. It alternates which Iris binary runs first and rejects incomplete
groups or checksum mismatches. Use a fixed power source, display mode and
workload. Compare repeated paired runs against the baseline-only control.
A host result with `boardEvidence=false` measures the host CPU. The test
does not measure camera capture or hardware video decode.

## Native stylus

Use an unlocked desktop. `./tb710fu-target --pen-check` checks that the
driver exposes the 8191-range raw, first-contact and successfully delivered
peak counters. The base driver may lack these counters. The tool reports
incompatible data instead of treating it as a zero count. Compare
`sh pen-service.sh` and `sh pen-service.sh --chain` before and after the
test. Direct and nested thresholds belong to different registry layers.
An absent value is unknown.

Run `./tb710fu-target --pen-guide` for the window-only sequence. Tap the
center, then hover, tap lightly five times, tap normally five times, make
three stationary double-clicks, and drag once. Each stage compares driver
edges, AppKit window events and view callbacks. A pressure change or movement
alone does not count as a new click. AppKit click counts and the elapsed
time between two down events answer different questions.

Only `--pen-path SECONDS`, `--pen-guide-hid` and `--pen-prompts` request
shared access to the matching built-in SPI stylus. Keep other input devices
idle. The prompt sequence interleaves twenty short or long contacts at two
pressure levels. Lift after each contact even if the view missed it.
`--pen-prompts --fine-pressure` adds a separate ten-band summary. A change of
focus, a missing or interrupted report, a held tip, more than one contact,
a different peak bin in the driver or an unmatched edge invalidates that
prompt. A complete driver contact with zero window clicks remains observable.

Version 2 records HID pressure from 0 through 8191. Peak bands start at
0, 2048, 4096 and 6144. Fine bands start at 0, 64, 128, 256, 512, 1024,
2048, 4096, 6144 and 7168. The 6144 crossing count measures sustained or
repeated high pressure, without predicting an OS click threshold. Duration
bands start at 0, 40 and 180 ms. Only aggregates are printed. Do not pool
these results with older 4095-range experiments.
