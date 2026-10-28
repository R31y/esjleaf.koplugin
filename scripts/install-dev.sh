#!/usr/bin/env bash
set -euo pipefail
source_dir=$(cd "$(dirname "$0")/.." && pwd)
runtime=${KOREADER_DIR:-}
profile=
while (( $# )); do
    case "$1" in
        --runtime) runtime=$2; shift 2;;
        --source) source_dir=$2; shift 2;;
        --profile) profile=$2; shift 2;;
        *) echo "Unknown argument $1" >&2; exit 2;;
    esac
done
source_dir=$(realpath "$source_dir")
runtime=$(realpath "$runtime")
test -f "$source_dir/main.lua" && test -f "$source_dir/_meta.lua"
test -f "$runtime/reader.lua" && test -d "$runtime/plugins"
if [[ -n "$profile" ]]; then mkdir -p "$profile/plugins"; target="$profile/plugins/esjzone.koplugin";
else target="$runtime/plugins/esjzone.koplugin"; fi
if [[ -L "$target" && "$(realpath "$target")" == "$source_dir" ]]; then echo 'Already linked'; exit 0; fi
if [[ -e "$target" || -L "$target" ]]; then echo "Refusing to replace existing $target" >&2; exit 1; fi
ln -s -- "$source_dir" "$target"
echo "Linked $target -> $source_dir"
