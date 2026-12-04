#!/usr/bin/env bash
# Long recording check: plays a 1 s, 1 kHz beep every 60 s for <minutes> minutes while
# recording, then compares beep positions in the file with when they were played.
# Usage: scripts/long-run.sh [minutes] [output-dir]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
minutes="${1:-32}"
out="${2:-$root/verification-output/long}"
rm -rf "$out"; mkdir -p "$out"
swiftc -O "$root/scripts/analyze.swift" -o "$root/.build/analyze"
swiftc -O "$root/scripts/tracks.swift" -o "$root/.build/tracks"
python3 "$root/scripts/make-tone.py" "$out/beep.wav" 1000 1 0.25

"$root/.build/release/meetrec" "$out" 2>"$out/meetrec.log" &
pid=$!
sleep 2
began=$(date +%s.%N)
for minute in $(seq 0 "$minutes"); do
    target=$(echo "$began + $minute * 60" | bc)
    sleep "$(echo "$target - $(date +%s.%N)" | bc | sed 's/^-.*/0/')"
    echo "$minute $(echo "$(date +%s.%N) - $began" | bc) $(ps -o %cpu=,rss= -p "$pid")" >>"$out/samples.log"
    afplay "$out/beep.wav"
done
sleep 2
kill -INT "$pid"; wait "$pid" || echo "meetrec exit $?"
total=$(echo "$(date +%s.%N) - $began + 2" | bc)

cat "$out/meetrec.log"
echo "wall_s (from launch): $total"
"$root/.build/analyze" "$out"/*.m4a --tone 1000 --window 10 --onsets
# The separate sources: equally long, and the system track in step with the mix at both ends.
"$root/.build/tracks" "$out"/*.m4a
echo "minute played_at_s cpu% rss_kb"; cat "$out/samples.log"
