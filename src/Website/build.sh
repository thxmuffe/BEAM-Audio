#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
out=builds/Website
rm -rf "$out"
mkdir -p "$out/manual" "$out/privacy"
cp src/Website/index.html src/styles/styles.css "$out/"
python3 -B scripts/session-report/examples.py "$out"
python3 scripts/website/docs.py src/Website
cp scripts/website/search.js "$out/manual/"
escript scripts/manual.escript . --text > "$out/manual/BEAM-Audio.txt"
pandoc src/Website/manual.html -f markdown-markdown_in_html_blocks-native_divs \
  --template src/Website/template.html -V base=../ -M pagetitle=Manual -o "$out/manual/index.html"
# Keep the existing App Store privacy URL.
pandoc docs/PRIVACY.md --template src/Website/template.html -V base=../ -o "$out/privacy/index.html"
