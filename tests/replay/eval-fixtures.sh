#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."

pairs=()
for trace in tests/replay/fixtures/*.trace.json; do
    truth="${trace%.trace.json}.truth.json"
    pairs+=("$trace" "$truth")
done

exec ./tests/replay/run.sh eval "$@" "${pairs[@]}"
