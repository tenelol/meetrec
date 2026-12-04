#!/usr/bin/env bash
# Real-machine verification of `meetrec --transcribe`. Builds speech with a known transcript
# using `say`, transcribes it with the release binary and measures the result.
# Needs macOS 26+, python3 with numpy, and the ja-JP and en-US speech models (macOS downloads
# them on first use). One section records with meetrec itself, which needs the recording
# permissions of scripts/verify.sh; system audio is captured before the volume control, so
# the speakers can stay muted.
# Usage: scripts/verify-transcribe.sh [output-dir]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$root/verification-output/transcribe}"
bin="$root/.build/release/meetrec"
eval_py="$root/scripts/transcribe-eval.py"
mkdir -p "$out"
work="$(mktemp -d "$out/run-XXXXXX")"
failures=0

section() { printf '\n=== %s ===\n' "$1"; }
pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1"; failures=$((failures + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1 [$2]"; fi; }
language() { [[ "$(basename "$1")" == ja* || "$(basename "$1")" == long-ja* ]] && echo ja-JP || echo en-US; }
# rate <score output>: the CER/WER percentage as a number
rate() { sed -E 's/^(CER|WER) ([0-9.]+)%.*/\2/' <<<"$1" | head -1; }
below() { awk -v v="$1" -v limit="$2" 'BEGIN { exit !(v <= limit) }'; }
now() { python3 -c 'import time; print(time.time())'; }

section "Build"
(cd "$root" && swift build -c release 2>&1 | tail -1)
"$bin" --version

section "Speech with a known transcript (say)"
if [[ ! -f "$out/ja-daily.wav" ]]; then python3 "$eval_py" build "$root/scripts/transcribe-corpus" "$out"; fi
ls "$out"/*.json | wc -l | xargs echo "reference files:"

section "Accuracy and speed per category (--timestamps)"
for wav in "$out"/ja-*.wav "$out"/en-*.wav; do
    name="$(basename "$wav" .wav)"
    start=$(now)
    "$bin" -t "$wav" --lang "$(language "$wav")" --timestamps --stdout >"$work/$name.txt" 2>"$work/$name.log"
    seconds=$(python3 -c "print(round($(now) - $start, 2))")
    result="$(python3 "$eval_py" score "$out/$name.json" "$work/$name.txt")"
    printf '%-16s %5ss  %s\n' "$name" "$seconds" "$result"
done
check "Japanese conversation is at most 5% CER" "below $(rate "$(python3 "$eval_py" score "$out/ja-daily.json" "$work/ja-daily.txt")") 5"
check "English conversation is at most 5% WER" "below $(rate "$(python3 "$eval_py" score "$out/en-daily.json" "$work/en-daily.txt")") 5"

section "Formats, sample rates, channels and noise (ja-business)"
python3 "$eval_py" variants "$out/ja-business.wav" "$work/variants" >/dev/null
variant_failures=$failures
for file in "$work"/variants/ja-business*; do
    name="$(basename "$file")"
    status=0
    "$bin" -t "$file" --stdout >"$work/variant.txt" 2>/dev/null || status=$?
    result="$(python3 "$eval_py" score "$out/ja-business.json" "$work/variant.txt")"
    printf '%-34s exit %s  %s\n' "$name" "$status" "$result"
    case "$name" in *noise0db*) limit=15 ;; *) limit=8 ;; esac
    if [[ $status != 0 ]] || ! below "$(rate "$result")" "$limit"; then fail "$name"; fi
done
check "all variants processed (limits: 8% CER, 15% at 0 dB SNR)" "[[ $failures == $variant_failures ]]"

section "A recording made by meetrec itself (system audio playing ja-business)"
mkdir "$work/recorded"
"$bin" "$work/recorded" 2>"$work/record.log" &
pid=$!
sleep 2
afplay "$out/ja-business.wav"
sleep 1
kill -INT "$pid"
wait "$pid" || true
grep -E 'Peak levels|Saved' "$work/record.log"
recording="$(ls "$work"/recorded/*.m4a | head -1)"
"$bin" -t "$recording" --timestamps 2>&1 | tail -2
result="$(python3 "$eval_py" score "$out/ja-business.json" "${recording%.m4a}.txt")"; echo "$result"
# The microphone is mixed in, so the score depends on how noisy the room is right now.
check "meetrec's own M4A transcribes (at most 15% CER with the room's sound mixed in)" "below $(rate "$result") 15"

section "Short and silent audio"
say -v Kyoko -o "$work/short.aiff" "こんにちは。"
"$bin" -t "$work/short.aiff" 2>"$work/short.log"; cat "$work/short.txt"
check "2-second clip is recognised" "grep -q 'こんにちは' '$work/short.txt'"
python3 "$root/scripts/make-tone.py" "$work/silence.wav" 1000 10 0
status=0; "$bin" -t "$work/silence.wav" 2>"$work/silence.log" || status=$?
cat "$work/silence.log"
check "silence: exit 0, empty transcript, warning" "[[ $status == 0 && ! -s '$work/silence.txt' ]] && grep -q 'no speech was recognised' '$work/silence.log'"

section "Output: stdout/stderr, existing files, paths"
mkdir -p "$work/会議 録音/2026年"
cp "$out/ja-daily.wav" "$work/会議 録音/2026年/定例 ミーティング.wav"
before="$(shasum "$work/会議 録音/2026年/定例 ミーティング.wav")"
(cd "$work/会議 録音" && "$bin" --transcribe "2026年/定例 ミーティング.wav" >"$work/file.out" 2>"$work/file.err")
check "relative path with Japanese and spaces" "[[ -s '$work/会議 録音/2026年/定例 ミーティング.txt' ]]"
check "nothing on stdout when saving a file" "[[ ! -s '$work/file.out' ]]"
check "progress and result path on stderr" "grep -q '^Transcribing: ' '$work/file.err' && grep -q '^Saved: .*定例 ミーティング.txt' '$work/file.err'"
"$bin" -t "$work/会議 録音/2026年/定例 ミーティング.wav" --stdout >"$work/stdout.out" 2>"$work/stdout.err"
check "--stdout prints exactly the transcript" "cmp -s '$work/stdout.out' '$work/会議 録音/2026年/定例 ミーティング.txt'"
check "--stdout writes no file" "[[ $(ls "$work/会議 録音/2026年" | wc -l) -eq 2 ]]"
"$bin" -t "$work/会議 録音/2026年/定例 ミーティング.wav" 2>/dev/null
check "second run goes to -2.txt, first is untouched" "cmp -s '$work/会議 録音/2026年/定例 ミーティング-2.txt' '$work/stdout.out' && cmp -s '$work/会議 録音/2026年/定例 ミーティング.txt' '$work/stdout.out'"
check "audio file is unchanged" "[[ '$before' == \"\$(shasum '$work/会議 録音/2026年/定例 ミーティング.wav')\" ]]"
check "no temporary files left" "[[ -z \"\$(find '$work' -name '.meetrec-*')\" ]]"

section "Errors"
expect_error() {  # expect_error <name> <exit code> <stderr pattern> <args...>
    local name="$1" code="$2" pattern="$3" status=0; shift 3
    "$bin" "$@" >"$work/error.out" 2>"$work/error.err" || status=$?
    check "$name: exit $code, explained on stderr, stdout empty" "[[ $status == $code && ! -s '$work/error.out' ]] && grep -q '$pattern' '$work/error.err'"
}
echo "not audio" >"$work/fake.mp3"
expect_error "missing file" 66 "Audio file not found" -t "$work/nope.m4a"
expect_error "directory" 66 "Not an audio file" -t "$work"
expect_error "not audio" 65 "Cannot read audio" -t "$work/fake.mp3"
expect_error "unsupported language" 69 "Fix: Pass one of these to --lang: .*ja-JP" -t "$out/ja-daily.wav" --lang tlh
expect_error "directory with --transcribe" 64 "Usage: meetrec" "$work" -t "$out/ja-daily.wav"
expect_error "--stdout without --transcribe" 64 "only apply together with --transcribe" --stdout
check "failed runs wrote nothing" "[[ ! -e '$out/ja-daily.txt' && ! -e '$work/fake.txt' ]]"

section "Long audio: speed, memory, dropped or repeated parts"
for spec in "35 ja-JP" "65 ja-JP" "35 en-US"; do
    set -- $spec
    name="long-${2:0:2}-$1min"
    if [[ ! -f "$out/$name.wav" ]]; then python3 "$eval_py" long "$out" "$1" "$2"; fi
    /usr/bin/time -l "$bin" -t "$out/$name.wav" --lang "$2" --timestamps --stdout >"$work/$name.txt" 2>"$work/$name.log"
    grep -E 'Transcribed' "$work/$name.log"
    awk '/ real /{printf "wall %.1f s, cpu %.1f s (meetrec process)\n", $1, $3 + $5} /maximum resident/{printf "peak memory %.1f MB (meetrec process)\n", $1 / 1048576}' "$work/$name.log"
    result="$(python3 "$eval_py" score-long "$out/$name.json" "$work/$name.txt")"; echo "$result"
    check "$name: order kept, nothing dropped or repeated" "grep -q 'time order ok' <<<\"\$result\" && grep -q 'audio): none' <<<\"\$result\""
done

section "Cancel"
for signal in INT TERM; do
    mkdir "$work/cancel-$signal"
    cp "$out/long-ja-35min.wav" "$work/cancel-$signal/long.wav"
    "$bin" -t "$work/cancel-$signal/long.wav" >"$work/cancel.out" 2>"$work/cancel.err" &
    pid=$!
    sleep 3
    start=$(now)
    # If the Mac is fast enough to have finished already, the checks below report it.
    kill "-$signal" "$pid" || true
    status=0; wait "$pid" || status=$?
    took=$(python3 -c "print(round($(now) - $start, 2))")
    tail -1 "$work/cancel.err"
    expected=$([[ $signal == INT ]] && echo 130 || echo 143)
    check "SIG$signal: exit $expected within 2 s (took ${took}s), nothing saved" \
        "[[ $status == $expected ]] && below $took 2 && [[ \$(ls -A '$work/cancel-$signal' | wc -l) -eq 1 && ! -s '$work/cancel.out' ]]"
done

section "No network access from meetrec (model already installed)"
# This denies the network to the meetrec process only. Recognition itself runs in a macOS
# service (localspeechrecognition), which the sandbox does not cover: it shows that meetrec
# sends nothing, not that the Mac as a whole is offline.
status=0
sandbox-exec -p '(version 1)(allow default)(deny network*)' "$bin" -t "$out/ja-daily.wav" --stdout >"$work/offline.txt" 2>"$work/offline.err" || status=$?
check "transcribes with network access denied to the process" "[[ $status == 0 ]] && cmp -s '$work/offline.txt' '$work/stdout.out'"

printf '\n%s\n' "$([[ $failures == 0 ]] && echo 'ALL PASSED' || echo "$failures FAILED")"
exit "$failures"
