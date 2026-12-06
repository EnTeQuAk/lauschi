#!/usr/bin/env bash
# Takes the store screenshots on an Appetize device.
#
# Usage: tool/appetize_screenshots.sh <build> <device>
#
# <build> is an .apk or the zipped simulator app from Codemagic's
# ios-simulator workflow, which the script uploads first, or the id of a
# build Appetize already has (b_...). Both need ENABLE_SAMPLE_TILES.
# <device> is an Appetize device id, for example iphone17promax,
# ipadpro129inch5thgeneration or pixeltablet (`appetize device list`).
#
# The run sets the app up the way a parent would: onboarding with the PIN
# 1111, then "Beispiel-Kacheln laden" in the parent area. The screenshots
# land in build/screenshots/<device>/. Every run uses minutes of the
# Appetize plan, so the session stops as soon as the run ends or fails.
# APPETIZE_API_TOKEN comes from .env.
set -euo pipefail

build=$1
device=$2
out="build/screenshots/$device"
mkdir -p "$out"

appetize() { npx -y @appetize/cli@0.33.1 "$@" --quiet; }

# Taps the element whose text or accessibility label matches.
tap() {
  appetize tap --select-text "$1" --timeout "${2:-20000}" >/dev/null ||
    { echo "No single element matches $1" >&2 && return 1; }
}

shot() {
  appetize screenshot "$out/$1.png" --settle --timeout 30000 >/dev/null
  echo "$out/$1.png"
}

# Waits until the text shows up, then lets the images settle before the shot.
shot_when() {
  appetize screenshot "$out/.wait.png" --timeout 60000 --select-text "$2" >/dev/null
  rm -f "$out/.wait.png"
  sleep "${3:-3}"
  shot "$1"
}

pin() { for _ in 1 2 3 4; do tap 1; done; }

# Android's navigation bar has a "Zurück" button of its own, so a back
# button's label matches twice there, and the device's back key does the
# same job. On iOS the app's own "Zurück" is tapped.
back() {
  case "$device" in
    pixel* | galaxy* | nexus*) appetize press back >/dev/null ;;
    *) tap Zurück ;;
  esac
}

# The tiles carry no text of their own besides their label, and the
# episodes of a show have changing titles, so the first episode is tapped
# where the grid puts it: three columns on a tablet, two on a phone.
case "$device" in
  ipad* | *tablet* | galaxytab*) first_tile=0.18,0.2 ;;
  *) first_tile=0.27,0.22 ;;
esac

if [[ -f $build ]]; then
  build=$(appetize build upload "$build" --wait --json |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["id"])')
  echo "Uploaded as $build"
fi

appetize session start "$device" --target "$build" --session-id lauschi-shots \
  --force --device-locale de-DE --device-timezone Europe/Berlin >/dev/null
# A failed step leaves the screen it stopped on in failed.png.
trap 'appetize screenshot "$out/failed.png" >/dev/null || true' ERR
trap 'appetize session stop >/dev/null || true' EXIT

# Onboarding: the parent PIN twice, then past the providers.
tap "Los geht's" 120000
pin
pin
tap Weiter

# The sample tiles, from the parent area's "Über lauschi".
tap Eltern-Bereich
pin
tap '/^Über lauschi/'
appetize swipe --direction up --distance 0.6 >/dev/null
tap '/^Beispiel-Kacheln laden/'
appetize screenshot "$out/.loaded.png" --timeout 240000 \
  --select-text '/^(Beispiel-Kacheln geladen|Laden fehlgeschlagen.*)$/' >/dev/null
rm -f "$out/.loaded.png"
back

# The parent area: its start page, the tiles and the free ARD shows.
shot_when 07_parent '/Kacheln verwalten/'
tap '/Kacheln verwalten/'
shot_when 04_tiles '/Pettersson/'
tap 'Hörspiel hinzufügen'
shot_when 09_discover_ard '/alle sendungen/i' 5

# The kid's side, from a fresh start of the app.
appetize app restart >/dev/null
shot_when 01_home '/^Bibi Blocksberg,/'
tap '/^Bibi Blocksberg,/'
shot 02_series
back
tap '/^Ohrenbär,/'
shot 06_ard

# ARD plays without an account, so the player shows an Ohrenbär episode.
appetize tap --select-position "$first_tile" >/dev/null
sleep 5
appetize screenshot "$out/03_player.png" >/dev/null
echo "$out/03_player.png"

# Home again, now with the bar of the episode that plays.
back
back
sleep 2
appetize screenshot "$out/01_home_playing.png" >/dev/null
echo "$out/01_home_playing.png"
