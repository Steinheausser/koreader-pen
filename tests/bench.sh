#!/bin/bash
# Prints how long the plugin takes with very much ink, for one or more
# versions of it. Nothing is judged; compare the numbers.
# usage: bench.sh <data folder> [plugin folder ...]     (default: this one)
# The data folder has long.pdf, long.epub (3000 and 11000 pages) and ink for
# them: pdf_30k_v6.lua, pdf_100k_v6.lua, epub_20k_v6.lua, epub_50k_v6.lua.
# KOREADER, WORK: see run_tests.sh.   LOOKUP: "0 2", ms added to every lookup
# of a text position (2 ms are what the X1 takes)
HERE=$(cd "$(dirname "$0")" && pwd)
DATA=$(cd "$1" && pwd) || exit 1
shift
[ $# -gt 0 ] || set -- "$HERE/../plugins/boox_pen.koplugin"
KOREADER=${KOREADER:-$HOME/koreader-bench/app/lib/koreader}
WORK=${WORK:-$HOME/koreader-bench/core/work}/bench
export SDL_VIDEODRIVER=dummy SDL_VIDEO_DRIVER=dummy KO_MULTIUSER=1 LC_ALL=C.UTF-8
rm -rf "$WORK" && mkdir -p "$WORK/home" || exit 1

lua() { (cd "$KOREADER" && HOME=$WORK/home ./luajit "$HERE/bench.lua" "$@" 2>&1 | grep '^load'); }

for plugin in "$@"; do
    plugin=$(cd "$plugin" && pwd)
    echo "=== $plugin"
    for ink in pdf_30k pdf_100k epub_20k epub_50k; do
        ext=${ink%%_*}; dir=$WORK/$ink; sidecar=$dir/long.sdr/boox_stylus_annotations
        rm -rf "$dir"; mkdir -p "$dir/long.sdr"
        ln "$DATA/long.$ext" "$dir/" 2>/dev/null || cp "$DATA/long.$ext" "$dir/"
        cp "$DATA/${ink}_v6.lua" "$sidecar.lua"
        echo "$ink as made:      $(lua "$plugin" "$dir/long.$ext" compact)"
        # From here on with an index, if this version writes one
        echo "$ink written by it: $(lua "$plugin" "$dir/long.$ext" open)"
        [ -f "$sidecar.journal" ] && echo "$ink with journal:  $(lua "$plugin" "$dir/long.$ext" open)"
        echo "$ink all rewritten: $(lua "$plugin" "$dir/long.$ext" compact)"
        [ $ext = epub ] || continue
        for ms in ${LOOKUP:-0 2}; do
            H=$WORK/reader; rm -rf "$H"; mkdir -p "$H/.config/koreader/plugins"
            ln -sfn "$plugin" "$H/.config/koreader/plugins/boox_pen.koplugin"
            ln -sfn "$HERE/penbench.koplugin" "$H/.config/koreader/plugins/penbench.koplugin"
            echo 'return { ["quickstart_shown_version"] = 999999999999, ["color_rendering"] = false, ["cre_partial_rerendering"] = false }' > "$H/.config/koreader/settings.reader.lua"
            (cd "$KOREADER" && HOME=$H XDG_CONFIG_HOME=$H/.config BOOX_PEN_BENCH=1 PENBENCH=1 PENBENCH_LOOKUP=$ms \
                EMULATE_READER_W=1680 EMULATE_READER_H=2240 EMULATE_READER_DPI=272 \
                timeout 900 ./reader.lua -d "$dir/long.epub" > "$WORK/reader_$ink.log" 2>&1)
            sed -n "s/^BENCH\t/$ink, +$ms ms per lookup: /p" "$WORK/reader_$ink.log"
        done
    done
done
