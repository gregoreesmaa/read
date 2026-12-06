#!/bin/sh
# Plugin renderer driver (spec docs/plugins-async-spec.md §3).
# Usage: read-plugin-render.sh probe <renderer>
#        read-plugin-render.sh render <renderer> <srcfile> <outfile>
# Env:   READ_THEME=dark|light (default: dark)
# probe: exit 0 when the renderer CLI exists, 1 otherwise.
# render: re-probes, renders SRC to OUT atomically (<dir>/.tmp-<basename> + rename).
set -eu

tool_for() {
    case "$1" in
        mermaid) echo "mmdc" ;;
        d2) echo "d2" ;;
        graphviz) echo "dot" ;;
        plantuml) echo "plantuml" ;;
        *) echo "" ;;
    esac
}

if [ "${1:-}" = "probe" ]; then
    tool=$(tool_for "${2:-}")
    [ -n "$tool" ] && command -v "$tool" >/dev/null 2>&1
    exit $?
fi

if [ "${1:-}" = "render" ]; then
    renderer="$2"; src="$3"; out="$4"
    tool=$(tool_for "$renderer")
    [ -n "$tool" ] || exit 1
    command -v "$tool" >/dev/null 2>&1 || exit 1
    theme="${READ_THEME:-dark}"
    out_dir=$(dirname "$out")
    out_base=$(basename "$out")
    # Preserve the output extension (.png / .svg) so tools like mmdc and d2
    # infer the format correctly, while still staging atomically in out_dir.
    tmp="$out_dir/.tmp-$out_base"
    case "$out_base" in
        *.svg) fmt="svg" ;;
        *) fmt="png" ;;
    esac
    # Drop any stale tmp from a crashed earlier run so a succeeding render
    # can never promote previous bytes.
    rm -f "$tmp"
    case "$renderer" in
        mermaid)
            if [ "$theme" = "dark" ]; then
                "$tool" -t dark -b transparent -i "$src" -o "$tmp"
            else
                "$tool" -i "$src" -o "$tmp"
            fi
            ;;
        d2)
            if [ "$theme" = "dark" ]; then
                "$tool" --theme=200 "$src" "$tmp"
            else
                "$tool" "$src" "$tmp"
            fi
            ;;
        graphviz)
            "$tool" -T"$fmt" "$src" -o "$tmp"
            ;;
        plantuml)
            # plantuml names its output after the input stem inside
            # OUTDIR, so render there and promote the stem output atomically.
            if [ "$theme" = "dark" ]; then
                "$tool" -darkmode -t"$fmt" -o "$out_dir" "$src"
            else
                "$tool" -t"$fmt" -o "$out_dir" "$src"
            fi
            stem=$(basename "$src"); stem=${stem%.*}
            [ -f "$out_dir/$stem.$fmt" ] && mv "$out_dir/$stem.$fmt" "$tmp"
            ;;
    esac
    [ -f "$tmp" ] && mv "$tmp" "$out"
    exit 0
fi

echo "usage: $0 probe|render ..." >&2
exit 2
