#!/bin/sh
# Fail unless the built fastdl tree has, for every generated map (mg_*) a server runs, each file a
# client downloads: plain, .bz2, and listed in downloadables.txt. See "Generated maps" in README.md.
#
#   check_maps.sh <fastdl tree> <server config .../insurgency>

set -eu

OUT="$1"
GAME="$2"

# Built before the generator wrote overviews: there is none to ship.
NO_OVERVIEW=" mg_gen0010_coop "

# Without it a wrong path would find no maps and pass.
[ -f "$GAME/mapcycle.txt" ] || { echo "No mapcycle.txt in $GAME" >&2; exit 1; }

maps=$({
  sed -n 's/^[[:space:]]*\(mg_[A-Za-z0-9_]*\).*/\1/p' "$GAME/mapcycle.txt"
  for f in "$GAME"/maps/mg_*.bsp; do
    if [ -e "$f" ]; then basename "$f" .bsp; fi
  done
} | sort -u)

status=0
count=0
for map in $maps; do
  count=$((count + 1))
  files="maps/$map.bsp maps/$map.nav maps/$map.txt"
  case "$NO_OVERVIEW" in
    *" $map "*) ;;
    *) files="$files resource/overviews/$map.txt materials/overviews/$map.vmt materials/overviews/$map.vtf" ;;
  esac
  for f in $files; do
    if [ ! -s "$OUT/$f" ] || [ ! -s "$OUT/$f.bz2" ] || ! grep -qxF "$f" "$OUT/downloadables.txt"; then
      echo "   missing: $f" >&2
      status=1
    fi
  done
  # The client must load the very map the server runs.
  if [ -e "$OUT/maps/$map.bsp" ] && ! cmp -s "$OUT/maps/$map.bsp" "$GAME/maps/$map.bsp"; then
    echo "   differs from the server's copy: maps/$map.bsp" >&2
    status=1
  fi
done

[ "$status" = 0 ] && echo "   $count generated map(s) complete"
exit "$status"
