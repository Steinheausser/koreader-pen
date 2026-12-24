#!/bin/bash
# Tests of toolbar, notes list and export in a real KOReader without a display.
# usage: ui_e2e.sh [bar|list|export ...]        (default: all)
# KOREADER  folder with reader.lua   DOCS  folder with inktest.epub and .pdf
# WORK      scratch folder, emptied  (screenshots land in WORK/shots)
HERE=$(cd "$(dirname "$0")" && pwd)
PLUGIN=$(cd "$HERE/../plugins/boox_pen.koplugin" && pwd)
KOREADER=${KOREADER:-$HOME/koreader-bench/app/lib/koreader}
DOCS=${DOCS:-$HOME/koreader-bench/docs/inktest}
WORK=${WORK:-$HOME/koreader-bench/ui-work}
export SDL_VIDEODRIVER=dummy SDL_VIDEO_DRIVER=dummy KO_MULTIUSER=1 LC_ALL=C.UTF-8
[ $# -gt 0 ] || set -- bar list export
rm -rf "$WORK" && mkdir -p "$WORK/shots" || exit 1
fail=0

# run <scenario> <name> <book> [W H DPI]
run() {
    local H=$WORK/home_$2 log=$WORK/shots/$1_$2.log
    mkdir -p "$H/.config/koreader/plugins"
    ln -sfn "$PLUGIN" "$H/.config/koreader/plugins/boox_pen.koplugin"
    ln -sfn "$HERE/uitest.koplugin" "$H/.config/koreader/plugins/uitest.koplugin"
    [ -f "$H/.config/koreader/settings.reader.lua" ] ||
        echo 'return { ["quickstart_shown_version"] = 999999999999, ["color_rendering"] = false }' > "$H/.config/koreader/settings.reader.lua"
    : > "$WORK/result.txt"
    (cd "$KOREADER" && HOME=$H XDG_CONFIG_HOME=$H/.config BOOX_PEN_BENCH=1 UITEST=$1 UITEST_NAME=$2 \
        UITEST_SPEC=$HERE/ui_spec.lua UITEST_OUT=$WORK \
        EMULATE_READER_W=${4:-1680} EMULATE_READER_H=${5:-2240} EMULATE_READER_DPI=${6:-272} \
        timeout 400 ./reader.lua -d "$3" > "$log" 2>&1)
    sed "s/^/[$2] /" "$WORK/result.txt"
    grep -q "^$1: [0-9]* checks, 0 failed" "$WORK/result.txt" || { fail=1; echo "== $1 $2 FAILED, log in $log"; }
    grep -E "BooxPen: (toolbar|thumbnail|export|plugin part|painting)|stack traceback" "$log" && fail=1
}
book() { mkdir -p "$WORK/$1"; cp "$DOCS/inktest.$2" "$WORK/$1/"; echo "$WORK/$1/inktest.$2"; }

for t in "$@"; do
    case $t in
        bar)
            run bar epub_x1 "$(book bar1 epub)"
            run bar epub_lumi "$(book bar2 epub)" 1650 2200 207
            run bar pdf_x1 "$(book bar3 pdf)" ;;
        list)
            run list epub_x1 "$(book list1 epub)"
            run list pdf_lumi "$(book list2 pdf)" 1650 2200 207
            mkdir -p "$WORK/list3"
            python3 - "$WORK/list3/long.pdf" <<'PY'
import sys
from PIL import Image, ImageDraw
pages = []
for n in range(1, 251):
    im = Image.new("L", (600, 800), 255)
    d = ImageDraw.Draw(im)
    d.text((250, 60), "Page %d" % n, fill=0)
    for y in range(120, 740, 22): d.line((60, y, 540, y), fill=120)
    pages.append(im)
pages[0].save(sys.argv[1], save_all=True, append_images=pages[1:], resolution=72)
PY
            run list200 long_x1 "$WORK/list3/long.pdf" ;;
        export)
            run export epub_x1 "$(book exp1 epub)"
            run export pdf_x1 "$(book exp2 pdf)"
            run export pdf_lumi "$(book exp3 pdf)" 1650 2200 207
            # Without its cross-reference table a PDF cannot be appended to
            book exp4 pdf > /dev/null
            head -c -400 "$WORK/exp4/inktest.pdf" > "$WORK/exp4/damaged.pdf"
            run export pdf_damaged "$WORK/exp4/damaged.pdf" ;;
        *) echo "unknown test $t"; fail=1 ;;
    esac
done
[ $fail = 0 ] && echo "ALL PASSED"
exit $fail
