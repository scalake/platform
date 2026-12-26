#!/bin/sh
# Runs the commands of docs/quickstart.md on this machine, which should be a
# clean one, and compares what they print. Installs from the files in $1.
set -eu
repo=$(cd "$(dirname "$0")/.." && pwd)
files=$(cd "$1" && pwd)
export SCALAKE_URL="file://$files"
work=$(mktemp -d)
cd "$work"

awk '/^```sh$/ { on = 1; next } /^```/ { on = 0 } on' "$repo/docs/quickstart.md" |
  sed "s#https://raw.githubusercontent.com/scalake/platform/main/#file://$repo/#" > commands.sh
awk '/^```text$/ { on = 1; next } /^```/ { on = 0 } on' "$repo/docs/quickstart.md" > expected
start=$(date +%s)
sh -eu commands.sh > printed
seconds=$(($(date +%s) - start))
grep -v '^Installed \|^Add it to' printed | diff expected - || { echo "the quickstart prints something else"; exit 1; }
[ "$seconds" -lt 120 ] || { echo "the quickstart takes $seconds s"; exit 1; }
echo "from install to the last answer in $seconds s"

# A changed file is refused and nothing is installed
mkdir changed other
cp "$files"/* changed/
for f in changed/*.tar.gz; do printf x >> "$f"; done
if SCALAKE_URL="file://$work/changed" SCALAKE_INSTALL="$work/other" sh "$repo/install.sh" 2> refused; then
  echo "a changed file was installed"; exit 1
fi
grep -q "checksum differs" refused
[ -z "$(ls -A other)" ]
if SCALAKE_URL="file://$work/nothing" SCALAKE_INSTALL="$work/other" sh "$repo/install.sh" 2> refused; then exit 1; fi
grep -q "cannot download" refused
echo "changed and missing files are refused"
