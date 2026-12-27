# BEAM Audio website

Run `bash Swarm_src/Website/build.sh` with Erlang/OTP, Python 3 and Pandoc.
Serve `builds/Website` with `python3 -m http.server --directory builds/Website`.
The site works under the GitHub Pages project path and on localhost.

The build uses the home page here and shared `Swarm_src/styles/styles.css`. It generates
a documentation index, keeps the App Store privacy URL and exports the
core's source index for browser search. No product checkout is required.
Keep historical material under `old-stuff/`. Both sites exclude those
directories and internal documentation from publication.

Set Settings → Pages → Source to GitHub Actions. The Website workflow
publishes the generated directory on relevant pushes to main or manual runs.
