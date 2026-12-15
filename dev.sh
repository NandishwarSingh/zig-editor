#!/bin/sh
bin="$(cd "$(dirname "$0")" && pwd)/zig-out/bin/ze"
"$bin" --dev "$@"
code=$?
while [ "$code" -eq 75 ]; do
    "$bin" --dev --restore
    code=$?
done
exit "$code"
