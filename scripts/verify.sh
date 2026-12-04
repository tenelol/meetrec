#!/usr/bin/env bash
# Real-hardware verification. Records with the built binary and measures the results.
# Needs microphone and system audio recording permission for the launching terminal.
# System audio is captured before the volume control, so this works with the speakers muted.
# Usage: scripts/verify.sh [output-dir]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$root/verification-output}"
bin="$root/.build/release/meetrec"
analyze="$root/.build/analyze"
tracks="$root/.build/tracks"
mkdir -p "$out"
failures=0

section() { printf '\n=== %s ===\n' "$1"; }
pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1"; failures=$((failures + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1 [$2]"; fi; }
field() { awk -v key="$2" '{ for (i = 1; i < NF; i++) if ($i == key) { print $(i + 1); exit } }' <<<"$1"; }
between() { awk -v v="$1" -v lo="$2" -v hi="$3" 'BEGIN { exit !(v >= lo && v <= hi) }'; }
newest() { ls -t "$1"/*.m4a 2>/dev/null | head -1; }

# record <dir> <seconds> <signal> [command to run 1 s after start]
record() {
    local dir="$1" seconds="$2" signal="$3" during="${4:-}"
    # An empty <dir> runs meetrec without arguments. meetrec is started directly (not in
    # a subshell) so that $! is its own PID and the signal reaches it.
    if [[ -n "$dir" ]]; then "$bin" "$dir" 2>"$out/last.log" & else "$bin" 2>"$out/last.log" & fi
    local pid=$!
    if [[ -n "$during" ]]; then sleep 1; eval "$during"; fi
    sleep "$seconds"
    kill "-$signal" "$pid"
    local status=0
    wait "$pid" || status=$?
    echo "$status"
}

section "Builds"
(cd "$root" && swift build 2>&1 | tail -1 && swift build -c release 2>&1 | tail -1)
swiftc -O "$root/scripts/analyze.swift" -o "$analyze"
swiftc -O "$root/scripts/tracks.swift" -o "$tracks"
python3 "$root/scripts/make-tone.py" "$out/tone1k.wav" 1000 10 0.25

section "System audio: 1 kHz tone at -12 dBFS for 10 s (plus microphone)"
dir="$out/tone"; rm -rf "$dir"
status=$(record "$dir" 2 INT "afplay '$out/tone1k.wav'")
cat "$out/last.log"
report=$("$analyze" "$(newest "$dir")" --tone 1000); echo "$report"
tone=$(grep '^tone' <<<"$report")
check "exit code 0" "[[ $status == 0 ]]"
check "AAC stereo 48 kHz" "grep -q 'codec: aac  channels: 2 sample_rate: 48000.0' <<<\"\$report\""
check "tone level within 0.5 dB of -12 dBFS" "between $(field "$tone" level_dbfs) -12.5 -11.5"
check "tone lasts 10 s (+-0.1)" "between $(field "$tone" active_s) 9.9 10.1"
check "no gaps inside the tone" "[[ $(field "$tone" gaps) == 0 ]]"
check "no clipped samples" "[[ $(field "$(grep '^peak' <<<"$report")" clipped_samples:) == 0 ]]"
check "no digital silence (microphone noise floor present)" "grep -q 'digital_silence: windows 0/' <<<\"\$report\""
check "system and microphone both reported" "grep -Eq 'system -1[12]\\.[0-9] dBFS, microphone -[0-9.]+ dBFS' '$out/last.log'"

section "Separate tracks: speech as system audio"
say -v Kyoko -o "$out/speech.aiff" "おはようございます。今日の会議を始めます。まず先週の進捗から確認しましょう。資料は昨日のうちに共有してあります。"
dir="$out/tracks"; rm -rf "$dir"
status=$(record "$dir" 12 INT "afplay '$out/speech.aiff' &")
report=$("$tracks" "$(newest "$dir")"); echo "$report"
check "exit code 0" "[[ $status == 0 ]]"
check "three audio tracks" "grep -q '^tracks: 3' <<<\"\$report\""
check "the mix is the only enabled track, stereo" "grep -q '^track 1: enabled yes channels 2 rate 48000 title \"Mix\"' <<<\"\$report\" && [[ \$(grep -c 'enabled yes' <<<\"\$report\") == 1 ]]"
check "microphone and system audio are mono tracks that players ignore" "grep -q '^track 2: enabled no channels 1 rate 48000 title \"Microphone\"' <<<\"\$report\" && grep -q '^track 3: enabled no channels 1 rate 48000 title \"System audio\"' <<<\"\$report\""
sync=$(grep '^sync' <<<"$report")
check "system track is in step with the mix (0 samples)" "[[ $(field "$sync" system_lag_samples_start) == 0 && $(field "$sync" system_lag_samples_end) == 0 ]]"
check "mix = microphone + system (remainder below -20 dB)" "between $(field "$sync" remainder_db) -200 -20"
check "tracks are equally long (within one AAC packet)" "between $(field "$sync" length_difference_samples) 0 1024"
check "the first track is what one-track tools read (AAC stereo 48 kHz)" "'$analyze' '$(newest "$dir")' | grep -q 'codec: aac  channels: 2 sample_rate: 48000.0'"

section "Silence: nothing playing (microphone only)"
dir="$out/silence"; rm -rf "$dir"
status=$(record "$dir" 5 INT)
cat "$out/last.log"
report=$("$analyze" "$(newest "$dir")"); echo "$report"
check "exit code 0" "[[ $status == 0 ]]"
check "system audio reported silent" "grep -q 'system silent, microphone -' '$out/last.log'"
check "duration about 5 s" "between $(field "$(grep '^duration' <<<"$report")" duration_s:) 4.3 5.3"

section "Short recording and stop right after start"
dir="$out/short"; rm -rf "$dir"
status=$(record "$dir" 1 INT)
report=$("$analyze" "$(newest "$dir")"); grep '^duration' <<<"$report"
check "1 s recording: exit 0" "[[ $status == 0 ]]"
check "1 s recording: duration 0.3-1.3 s" "between $(field "$(grep '^duration' <<<"$report")" duration_s:) 0.3 1.3"
dir="$out/immediate"; rm -rf "$dir"
status=$(record "$dir" 0.25 INT)
cat "$out/last.log"
if [[ -n "$(newest "$dir")" ]]; then
    check "immediate stop: saved file decodes" "'$analyze' '$(newest "$dir")' >/dev/null"
    check "immediate stop: exit 0" "[[ $status == 0 ]]"
else
    check "immediate stop: nothing saved is reported with a non-zero exit" "[[ $status != 0 ]] && grep -Eq 'Nothing was saved|No audio was captured' '$out/last.log'"
fi

section "Signals"
for signal in TERM HUP; do
    dir="$out/sig$signal"; rm -rf "$dir"
    status=$(record "$dir" 3 "$signal")
    report=$("$analyze" "$(newest "$dir")")
    check "SIG$signal: exit 0 and playable (~3 s)" "[[ $status == 0 ]] && between $(field "$(grep '^duration' <<<"$report")" duration_s:) 2.3 3.3"
done
dir="$out/sigKILL"; rm -rf "$dir"
status=$(record "$dir" 12 KILL)
report=$("$analyze" "$(newest "$dir")" 2>&1) || true
echo "$report" | grep -E '^duration|rror' || true
check "SIGKILL: fragments written so far still decode (>= 5 s of 12 s)" "between $(field "$(grep '^duration' <<<"$report")" duration_s:) 5 12.5"
report=$("$tracks" "$(newest "$dir")" 2>&1) || true
echo "$report"
check "SIGKILL: the source tracks decode as far as the mix" "[[ \$(grep -Ec '^track [123]: .* seconds ([5-9]|1[0-2])\.' <<<\"\$report\") == 3 ]]"

section "Losing stderr and signals right at launch"
# The reader of stderr exits after one line, so later writes fail with EPIPE (as after a
# closed terminal). The recording must still be finalized.
dir="$out/brokenpipe"; rm -rf "$dir"
"$bin" "$dir" 2> >(head -1 >/dev/null) &
pid=$!
sleep 3
kill -INT "$pid"; status=0; wait "$pid" || status=$?
report=$("$analyze" "$(newest "$dir")")
check "broken stderr: exit 0 and finalized (~3 s)" "[[ $status == 0 ]] && between $(field "$(grep '^duration' <<<"$report")" duration_s:) 2.0 3.3"
check "broken stderr: file has a regular (non-fragmented) header" "! grep -q moof '$(newest "$dir")'"

dir="$out/atlaunch"; rm -rf "$dir"
began=$(date +%s.%N)
"$bin" "$dir" 2>"$out/last.log" &
pid=$!
kill -TERM "$pid"; status=0; wait "$pid" || status=$?
took=$(echo "$(date +%s.%N) - $began" | bc)
cat "$out/last.log"; echo "status $status after ${took}s"
check "signal at launch: exits within 3 s" "between $took 0 3"
if [[ -n "$(newest "$dir")" ]]; then
    check "signal at launch: saved file decodes, exit 0" "[[ $status == 0 ]] && '$analyze' '$(newest "$dir")' >/dev/null"
else
    # Before meetrec has installed its handlers the default action applies, without a message.
    check "signal at launch: exits with 128+SIGTERM and leaves no file" "[[ $status == 143 && -z \"\$(ls -A '$dir' 2>/dev/null)\" ]]"
fi

section "Repeated recordings and paths with spaces / Japanese"
dir="$out/会議 録音/2026年"; rm -rf "$out/会議 録音"
ok=1
for i in 1 2 3 4 5; do
    status=$(record "$dir" 1 INT)
    [[ $status == 0 ]] || ok=0
done
check "5 consecutive recordings exit 0" "[[ $ok == 1 ]]"
check "5 distinct files, none overwritten" "[[ $(ls "$dir"/*.m4a | wc -l) -eq 5 ]]"
check "all 5 files decode" "for f in \"$dir\"/*.m4a; do '$analyze' \"\$f\" >/dev/null || exit 1; done"
rm -rf "$out/relative"
status=$(cd "$out" && record relative/sub 1 INT)
check "relative path is created under the working directory" "[[ $status == 0 && -n \"\$(ls '$out/relative/sub'/*.m4a)\" ]]"
status=$(cd "$out/relative" && record "" 1 INT)
check "no argument saves into the working directory" "[[ $status == 0 && -n \"\$(ls '$out/relative'/*.m4a)\" ]]"

section "Duration matches wall time, CPU and memory (60 s)"
dir="$out/minute"; rm -rf "$dir"
"$bin" "$dir" 2>"$out/last.log" &
pid=$!
sleep 1
began=$(date +%s.%N)
: >"$out/ps.log"
for _ in $(seq 1 12); do sleep 5; ps -o %cpu=,rss= -p "$pid" >>"$out/ps.log"; done
kill -INT "$pid"; wait "$pid" || true
wall=$(echo "$(date +%s.%N) - $began + 1" | bc)
report=$("$analyze" "$(newest "$dir")")
duration=$(field "$(grep '^duration' <<<"$report")" duration_s:)
echo "wall ${wall}s, file ${duration}s"; cat "$out/ps.log"
check "file duration within 1 s of wall time" "between $(echo "$wall - $duration" | bc) -0.2 1.0"
check "CPU stays below 10%" "awk '\$1 > 10 { bad = 1 } END { exit bad }' '$out/ps.log'"
check "memory stays below 100 MB and does not grow by more than 5 MB" "awk 'NR == 2 { first = \$2 } { last = \$2; if (\$2 > 102400) bad = 1 } END { exit bad || (last - first > 5120) }' '$out/ps.log'"

printf '\n%d check(s) failed\n' "$failures"
exit "$((failures > 0))"
