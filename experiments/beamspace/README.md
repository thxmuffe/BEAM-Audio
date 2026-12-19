# BEAM Space layout study

Run `beamspace --ui` with the core aliases on PATH, or run `aliases/beamspace --ui`
from BEAM-Audio. The launcher uses npm, Node.js and Python 3. It installs pinned
Three.js and esbuild versions under builds/beamspace on first use and opens
a local file in your browser. Subsequent runs work offline.

Select 1–24 independent output channels. One output faces an illustrative
listener, two form an equilateral stereo triangle with the listener, and
larger groups start on a ring. Drag to orbit and scroll to zoom. Select a
point to edit its height. Changing spacing or count resets the positions.

Export GLB saves the points in metres with Y up, including names and glTF
extras for role and position origin. The grid and guide lines stay in the
viewer. The launcher reads ~/.beamaudio/calibration.json on each launch and embeds
the latest local snapshot in builds/beamspace/index.html. Relaunch after
calibrating. Select an output or microphone to inspect measured response
and hover over the graph to read individual bands. The default 2 m spacing
and microphone positions are illustrative. Explore simulation restores
the arbitrary channel count controls. No Session or audio connection is used.
