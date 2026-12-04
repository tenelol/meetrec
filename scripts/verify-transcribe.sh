#!/usr/bin/env bash
# Real-machine verification of `meetrec --transcribe`. Builds speech with a known transcript
# using `say`, transcribes it with the release binary and measures the result.
# Needs macOS 26+, python3 with numpy and scipy, and the ja-JP and en-US speech models (macOS downloads
# them on first use). One section records with meetrec itself, which needs the recording
# permissions of scripts/verify.sh; system audio is captured before the volume control, so
# the speakers can stay muted.
# Usage: scripts/verify-transcribe.sh [output-dir]
# MEETREC_SKIP_RECORDING=1 leaves out the sections that record (no audio devices, e.g. lid closed).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
out="${1:-$root/verification-output/transcribe}"
bin="$root/.build/release/meetrec"
eval_py="$root/scripts/transcribe-eval.py"
quality_py="$root/scripts/quality-eval.py"
pack="$root/.build/release/meetrec-pack"
mkdir -p "$out"
work="$(mktemp -d "$out/run-XXXXXX")"
failures=0
skipped=0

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
if [[ "${MEETREC_SKIP_RECORDING:-}" == 1 ]]; then
    echo "SKIP: not recording (MEETREC_SKIP_RECORDING=1)"; skipped=$((skipped + 1))
else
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
fi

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
    check "$name: order kept, at most one block in twenty far from its text" "grep -q 'time order ok' <<<\"\$result\" && grep -q '(few)' <<<\"\$result\""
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

section "Two sources: a call with a local and a remote side (see quality-eval.py meeting)"
# Headphones or loudspeakers, speech that overlaps, a quiet microphone, echo that distorts,
# moves or sits in noise. Each variant is packed into a recording file as the recorder writes it.
if [[ ! -f "$out/meeting/headset/mic.wav" ]]; then python3 "$quality_py" meeting "$root/scripts/meeting-corpus/ja-standup.txt" "$out/meeting"; fi
failures_before_meeting=$failures
for directory in "$out"/meeting/*/; do
    name="$(basename "$directory")"
    [[ -f "$directory/reference.json" ]] || continue
    rm -f "$work/$name.m4a"
    "$pack" "$directory/mic.wav" "$directory/system.wav" "$work/$name.m4a"
    "$bin" -t "$work/$name.m4a" --speakers --timestamps --stdout >"$work/$name.speakers.txt" 2>/dev/null
    result="$(python3 "$quality_py" meeting-check "$directory" "$work/$name.speakers.txt")"
    printf '%-20s %s\n' "$name" "$result"
    all="$(sed -E 's/^CER all ([0-9.]+)%.*/\1/' <<<"$result")"
    wrong="$(sed -E 's/.*wrong side: ([0-9]+).*/\1/' <<<"$result")"
    # Echo that overlaps local speech can leave a fragment behind; one short line is tolerated.
    if ! below "$all" 10 || [[ $wrong -gt 1 ]] || ! grep -q 'time order ok' <<<"$result"; then fail "$name"; fi
done
check "every variant: at most 10% CER, at most one line on the wrong side, time order kept" "[[ \$failures == \$failures_before_meeting ]]"
sample="$work/speakers.m4a"
"$bin" -t "$sample" --stdout >"$work/plain.txt" 2>/dev/null
check "without --speakers the same sentences come out unnamed" "[[ \$(wc -l <'$work/plain.txt') == \$(wc -l <'$work/speakers.speakers.txt') ]] && ! grep -Eq '^(Me|Remote): ' '$work/plain.txt'"
check "source tracks do not change what one-track tools get" "afinfo '$sample' | grep -q 'Num Tracks:     3' && afconvert -f WAVE -d LEI16 '$sample' '$work/first-track.wav'"

section "Output formats"
"$bin" -t "$sample" --speakers --format json 2>/dev/null
"$bin" -t "$sample" --speakers --format srt 2>/dev/null
"$bin" -t "$sample" --speakers --timestamps 2>/dev/null
check "one file per format, named after the recording" "[[ -s '$work/speakers.json' && -s '$work/speakers.srt' && -s '$work/speakers.txt' ]]"
check "JSON parses, has times in order, speakers and the language" "python3 - '$work/speakers.json' <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8'))
s = d['segments']
assert d['language'] == 'ja-JP' and d['duration'] > 100 and len(s) > 20
assert all(x['end'] >= x['start'] >= 0 and x['text'] and x['speaker'] in ('me', 'remote') for x in s)
assert [x['start'] for x in s] == sorted(x['start'] for x in s)
assert {x['speaker'] for x in s} == {'me', 'remote'}
PY"
check "SRT is numbered cues with increasing times" "python3 - '$work/speakers.srt' <<'PY'
import re, sys
text = open(sys.argv[1], encoding='utf-8').read()
cues = re.findall(r'(\d+)\n(\d\d):(\d\d):(\d\d),(\d{3}) --> (\d\d):(\d\d):(\d\d),(\d{3})\n(Me|Remote): [^\n]+\n\n', text)
assert len(cues) > 20 and ''.join(re.findall(r'\d+\n[^\n]+ --> [^\n]+\n[^\n]+\n\n', text)) == text
assert [int(c[0]) for c in cues] == list(range(1, len(cues) + 1))
ms = lambda h, m, s, f: ((int(h) * 60 + int(m)) * 60 + int(s)) * 1000 + int(f)
starts = [ms(*c[1:5]) for c in cues]
assert starts == sorted(starts) and all(ms(*c[5:9]) > ms(*c[1:5]) for c in cues)
PY"
"$bin" -t "$sample" --format json --stdout >"$work/stdout.json" 2>/dev/null
check "--format with --stdout prints that format and writes no file" "python3 -c 'import json,sys; json.load(open(sys.argv[1]))' '$work/stdout.json' && [[ ! -e '$work/speakers-2.json' ]]"
"$bin" -t "$out/ja-daily.wav" --format srt --stdout >"$work/plain.srt" 2>/dev/null
check "audio without source tracks: SRT without speakers" "grep -q '^1$' '$work/plain.srt' && ! grep -Eq '^(Me|Remote): ' '$work/plain.srt'"
expect_error "--speakers on audio without source tracks" 65 "No separate microphone and system audio tracks" -t "$out/ja-daily.wav" --speakers
expect_error "unknown format" 64 "Usage: meetrec" -t "$out/ja-daily.wav" --format xml
expect_error "--auto-transcribe with --transcribe" 64 "Usage: meetrec" -t "$out/ja-daily.wav" --auto-transcribe

section "Record and transcribe in one go (--auto-transcribe)"
if [[ "${MEETREC_SKIP_RECORDING:-}" == 1 ]]; then
    echo "SKIP: not recording (MEETREC_SKIP_RECORDING=1)"; skipped=$((skipped + 1))
else
mkdir "$work/auto"
"$bin" "$work/auto" --auto-transcribe --speakers --timestamps 2>"$work/auto.log" &
pid=$!
sleep 2
afplay "$out/ja-business.wav"
sleep 1
kill -INT "$pid"
status=0; wait "$pid" || status=$?
grep -E 'Saved|Transcribed|Peak' "$work/auto.log"
recording="$(ls "$work"/auto/*.m4a | head -1)"
check "exit 0, recording and transcript saved next to each other" "[[ $status == 0 && -s '${recording%.m4a}.txt' ]]"
grep '] Remote: ' "${recording%.m4a}.txt" | sed -E 's/^(\[[0-9:]+\]) Remote: /\1 /' >"$work/auto-remote.txt"
result="$(python3 "$eval_py" score "$out/ja-business.json" "$work/auto-remote.txt")"; echo "$result"
check "what was played is on the remote side (at most 5% CER)" "below $(rate "$result") 5"

mkdir "$work/auto-cancel"
"$bin" "$work/auto-cancel" --auto-transcribe 2>"$work/auto-cancel.log" &
pid=$!
sleep 2
afplay "$out/ja-business.wav"
kill -INT "$pid"
# The second Ctrl+C arrives while the transcript is being made.
for _ in $(seq 1 200); do grep -q '^Transcribing: ' "$work/auto-cancel.log" && break; sleep 0.02; done
kill -INT "$pid" 2>/dev/null || true
status=0; wait "$pid" || status=$?
tail -3 "$work/auto-cancel.log"
if grep -q 'Cancelled. No transcript was saved.' "$work/auto-cancel.log"; then
    check "cancelled transcript: exit 130, recording kept, no transcript, hint how to repeat" \
        "[[ $status == 130 ]] && ls '$work'/auto-cancel/*.m4a >/dev/null && ! ls '$work'/auto-cancel/*.txt 2>/dev/null && grep -q 'meetrec --transcribe' '$work/auto-cancel.log'"
else
    # The transcript was finished before the signal arrived; nothing to judge.
    echo "SKIP: the transcript was done before the second signal (exit $status)"
fi
fi

section "A long call with two sources (65 minutes, loudspeakers, overlapping speech)"
long="$out/long-meeting/speakers-overlap-65min"
if [[ ! -f "$long/mic.wav" ]]; then
    python3 "$quality_py" meeting-long "$out/meeting" speakers-overlap 65
    mkdir -p "$out/long-meeting" && mv "$out/meeting/speakers-overlap-65min" "$long"
fi
rm -f "$work/long-meeting.m4a"
"$pack" "$long/mic.wav" "$long/system.wav" "$work/long-meeting.m4a"
ls -l "$work/long-meeting.m4a" | awk '{printf "recording: %.1f MB\n", $5 / 1048576}'
/usr/bin/time -l "$bin" -t "$work/long-meeting.m4a" --speakers --timestamps --stdout >"$work/long-meeting.txt" 2>"$work/long-meeting.log"
grep -E 'Transcribed' "$work/long-meeting.log"
awk '/ real /{printf "wall %.1f s, cpu %.1f s (meetrec process)\n", $1, $3 + $5} /maximum resident/{printf "peak memory %.1f MB (meetrec process)\n", $1 / 1048576}' "$work/long-meeting.log"
result="$(python3 "$quality_py" meeting-check "$long" "$work/long-meeting.txt")"; echo "$result"
check "long call: at most 10% CER, nothing on the wrong side, time order kept" \
    "below $(sed -E 's/^CER all ([0-9.]+)%.*/\1/' <<<"$result") 10 && grep -q 'wrong side: 0;' <<<\"\$result\" && grep -q 'time order ok' <<<\"\$result\""
check "memory stays below 200 MB" "awk '/maximum resident/{exit !(\$1 < 200 * 1048576)}' '$work/long-meeting.log'"

printf '\n%s\n' "$([[ $failures == 0 ]] && echo 'ALL PASSED' || echo "$failures FAILED")"
[[ $skipped == 0 ]] || echo "$skipped section(s) skipped: the recording was not verified"
exit "$failures"
