# Device compatibility

Record what worked on a physical Device. Support is specific to the tested
route and software version. An installation or a working network connection
alone says nothing about acoustic sync. These initial reports predate the
current build.

| Device or peripheral | Observed | Still to check |
|---|---|---|
| Apple MacBook Air, built-in speakers | Played during physical calibration after switching from Bluetooth | Repeatability on current macOS and build |
| Klipsch R-15PM over Bluetooth on macOS | Played in the same round | Reconnect latency and timing stability |
| Apple iPhone 12 mini | Switched to its own speaker during calibration and streamed on mobile data | Continuous mic capture across the switch |
| Apple iPhone XR | Participated as a Session listener | Current output timing and recovery |
| Android projector, exact model and ABI unconfirmed | Headless runtime ran per field report. Manual timing adjustments were needed | Cold boot, measured sync and sustained playback |

See the [validation history](PROGRESS.md) for physical round 3E9FB695 and
mobile observations. The projector report is from 2026-12-31. Linux lab
runs used a silent sink and establish no physical audio compatibility.

When adding a result, include the model, OS or firmware, build, connection,
input and output channels, operation tested, date and evidence. Record
failures alongside successes. Keep prospective purchases out of this list.
