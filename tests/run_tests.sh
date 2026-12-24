#!/bin/bash
# Runs all tests on Linux against an unpacked desktop KOReader.
# usage: run_tests.sh [lint|unit|anchor|fuzz|contacts|e2e ...]     (default: all)
# KOREADER  folder with reader.lua   DOCS  folder with inktest.epub and .pdf
# WORK      scratch folder, emptied  (screenshots land in WORK/shots)
HERE=$(cd "$(dirname "$0")" && pwd)
PLUGIN=$(cd "$HERE/../plugins/boox_pen.koplugin" && pwd)
KOREADER=${KOREADER:-$HOME/koreader-bench/app/lib/koreader}
export DOCS=${DOCS:-$HOME/koreader-bench/docs/inktest}
export WORK=${WORK:-$HOME/koreader-bench/core/work}
export HERE PLUGIN KOREADER
export SDL_VIDEODRIVER=dummy SDL_VIDEO_DRIVER=dummy KO_MULTIUSER=1 LC_ALL=C.UTF-8
[ $# -gt 0 ] || set -- lint unit anchor fuzz contacts e2e
rm -rf "$WORK" && mkdir -p "$WORK/unit" || exit 1
cd "$KOREADER" || exit 1
fail=0
for t in "$@"; do
    echo "== $t"
    case $t in
        lint) ./luajit "$HERE/lint.lua" "$PLUGIN"/*.lua "$PLUGIN"/backends/*.lua ;;
        unit) HOME="$WORK/unit" ./luajit "$HERE/unit_spec.lua" "$PLUGIN" "$HERE" "$WORK/unit" ;;
        anchor) mkdir -p "$WORK/anchor" && ./luajit "$HERE/anchor_spec.lua" "$PLUGIN" "$HERE" "$WORK/anchor" ;;
        fuzz) mkdir -p "$WORK/fuzz" && ./luajit "$HERE/storage_fuzz.lua" "$PLUGIN" "$HERE" "$WORK/fuzz" ;;
        contacts) ./luajit "$HERE/contacts_spec.lua" "$PLUGIN" ;;
        e2e) "$HERE/e2e.sh" ;;
        *) echo "unknown test $t"; false ;;
    esac || { fail=1; echo "== $t FAILED"; }
done
[ $fail = 0 ] && echo "ALL PASSED"
exit $fail
