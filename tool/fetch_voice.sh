#!/usr/bin/env bash
# Downloads the voice that reads titles aloud into assets/voice/: Piper's
# German voice Thorsten (CC0, https://www.thorsten-voice.de) in the smaller
# int8 version, and the eSpeak NG data (GPLv3) it needs for German and for
# the English words in titles. 19 MB, so it isn't in git.
set -euo pipefail

name=vits-piper-de_DE-thorsten-medium-int8
sha256=07e240b7b9c1fc9211d5a69512f8cbe11b3286c2ed79c15c076ac6ed427fdf13
url=https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/$name.tar.bz2

cd "$(dirname "$0")/.."
target=assets/voice
if [ "$(cat "$target/.sha256" 2>/dev/null)" = "$sha256" ]; then
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl --fail --silent --show-error --location --retry 3 -o "$tmp/voice.tar.bz2" "$url"
echo "$sha256  $tmp/voice.tar.bz2" | shasum -a 256 -c -
tar xjf "$tmp/voice.tar.bz2" -C "$tmp"

rm -rf "$target"
mkdir -p "$target/espeak-ng-data/lang/gmw"
cp "$tmp/$name/de_DE-thorsten-medium.onnx" "$tmp/$name/tokens.txt" "$target/"
for file in phontab phonindex phondata intonations de_dict en_dict lang/gmw/de lang/gmw/en; do
  cp "$tmp/$name/espeak-ng-data/$file" "$target/espeak-ng-data/$file"
done
echo "$sha256" > "$target/.sha256"
