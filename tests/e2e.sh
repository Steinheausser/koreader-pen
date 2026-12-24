#!/bin/bash
# End-to-end tests in a real KOReader without a display; called by run_tests.sh.
# usage: e2e.sh [scenario ...]
: "${WORK:?run it through run_tests.sh}" "${PLUGIN:?}" "${KOREADER:?}" "${DOCS:?}"
OUT=$WORK/shots
mkdir -p "$OUT"
rm -f "$OUT/result.txt"
fail=0

# run <scenario> <home> <book> [W H DPI]
run() {
    local H=$WORK/$2 before
    mkdir -p "$H/.config/koreader/plugins"
    ln -sfn "$PLUGIN" "$H/.config/koreader/plugins/boox_pen.koplugin"
    ln -sfn "$HERE/pentest.koplugin" "$H/.config/koreader/plugins/pentest.koplugin"
    # Without the quick start guide
    [ -f "$H/.config/koreader/settings.reader.lua" ] ||
        echo 'return { ["quickstart_shown_version"] = 999999999999, ["color_rendering"] = false }' > "$H/.config/koreader/settings.reader.lua"
    (cd "$KOREADER" && HOME=$H XDG_CONFIG_HOME=$H/.config BOOX_PEN_BENCH=1 PENTEST=$1 PENTEST_OUT=$OUT \
        PENTEST_SECOND=$SECOND EMULATE_READER_W=${4:-1680} EMULATE_READER_H=${5:-2240} EMULATE_READER_DPI=${6:-272} \
        timeout 300 ./reader.lua -d "$3" > "$OUT/$1_$2.log" 2>&1)
    [ $? = 124 ] && { echo "$1: timed out" >> "$OUT/result.txt"; }
    if ! grep -q "^$1: [0-9]* checks, 0 failed" "$OUT/result.txt"; then
        fail=1; echo "== $1 ($2) FAILED, log in $OUT/$1_$2.log"
    fi
    grep -E "BooxPen: (backend|painting|plugin part)|stack traceback" "$OUT/$1_$2.log" && fail=1
    # Each run is judged on its own
    cat "$OUT/result.txt"; cat "$OUT/result.txt" >> "$OUT/all_results.txt"; : > "$OUT/result.txt"
    (cd "$OUT" && for f in $1_*.png; do [ -f "$f" ] && [ "${f#*@}" = "$f" ] && mv "$f" "${f%.png}@$2.png"; done)
}

book() { mkdir -p "$WORK/$1"; cp "$DOCS/inktest.epub" "$DOCS/inktest.pdf" "$WORK/$1/"; }
legacy() {
    mkdir -p "$WORK/$1/inktest.sdr"
    echo 'return {version=5,next_id=2,pages={["3"]={{id=1,w=5,c=0,p={0.3,0.4,0.5,0.33,0.42,0.5,0.36,0.44,0.5}}}},anchored={}}' \
        > "$WORK/$1/inktest.sdr/boox_stylus_annotations.lua"
}

want() { [ -z "$ONLY" ] || [[ " $ONLY " == *" $1 "* ]]; }
ONLY="$*"
book books; book old1; book old2; book two
if want epub; then
    run epub_write x1 "$WORK/books/inktest.epub"
    run epub_reopen x1 "$WORK/books/inktest.epub"
    # The same files on the other device: another home, another screen
    run epub_reopen lumi "$WORK/books/inktest.epub" 1650 2200 207
fi
rm -rf "$WORK/books/inktest.sdr" # both books share a folder name
if want pdf; then
    run pdf_write x1 "$WORK/books/inktest.pdf"
    run pdf_reopen x1 "$WORK/books/inktest.pdf"
    run pdf_reopen lumi "$WORK/books/inktest.pdf" 1650 2200 207
fi
if want legacy; then
    legacy old1; run epub_legacy lumi "$WORK/old1/inktest.epub" 1650 2200 207
    legacy old2; run pdf_legacy lumi "$WORK/old2/inktest.pdf" 1650 2200 207
fi
if want switch; then
    mv "$WORK/two/inktest.pdf" "$WORK/two/other.pdf"
    SECOND=$WORK/two/other.pdf run switch x1 "$WORK/two/inktest.epub"
fi
exit $fail
