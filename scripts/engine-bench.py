#!/usr/bin/env python3
"""Compares recognition engines on the same audio with the same scoring (transcribe-eval.py).

  engine-bench.py <speech-dir> <out-dir> <name>=<spec> [...]

  specs:  apple:<meetrec binary>
          whispercpp:<whisper-cli>:<ggml model>[:<vad model>]
          whisperkit:<whisperkit-cli>:<model folder>

<speech-dir> is what transcribe-eval.py and quality-eval.py built (categories, conditions/,
meeting/, long-ja-35min.wav). Every engine gets 16 kHz mono float WAV, one file per run, and
is timed as a whole process.

What the numbers do and do not say:
- Time includes loading the model. whisper.cpp and WhisperKit load theirs in every run;
  Apple's recognition lives in a system service that keeps its model between runs. For the
  speed of recognition itself, look at the long file, where loading hardly counts.
- Apple's recognition runs in that service, not in meetrec. Its CPU time and memory are
  read from the service process (cpu = meetrec + service) and include whatever else the
  service did in that time.
- "apple" is meetrec as shipped, which drops what the engine returns for digital silence.
  nothing-silence therefore tests that filter; nothing-noise tests the engines alike. Results go to <out-dir>/<name>/ and
<out-dir>/<name>.json. Nothing here is part of meetrec; whisper.cpp and WhisperKit were built
from source for the comparison only.
"""
import importlib.util, json, os, re, subprocess, sys, threading, time
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("te", os.path.join(HERE, "transcribe-eval.py"))
te = importlib.util.module_from_spec(spec); spec.loader.exec_module(te)


def stamp(seconds):
    seconds = int(seconds)
    return f"[{seconds // 3600:02d}:{seconds // 60 % 60:02d}:{seconds % 60:02d}]"


def service_usage():
    """(resident bytes, CPU seconds so far) of Apple's speech recognition service."""
    memory, cpu = 0, 0.0
    out = subprocess.run(["ps", "-axo", "rss=,time=,comm="], capture_output=True, text=True).stdout
    for line in out.splitlines():
        if "localspeechrecognition" in line:
            rss, used = line.split()[:2]
            days, _, clock = used.rpartition("-")
            parts = [float(p) for p in clock.split(":")]
            memory += int(rss) * 1024
            cpu += float(days or 0) * 86400 + sum(p * 60 ** i for i, p in enumerate(reversed(parts)))
    return memory, cpu


def service_memory(stop, peak):
    """Apple's recognition runs in a system service; its memory is not in the caller's."""
    while not stop.is_set():
        peak[0] = max(peak[0], service_usage()[0])
        stop.wait(0.3)


def run(command, watch_service=False):
    """Returns (stdout, seconds, cpu seconds, peak bytes of the process, peak bytes of the speech service)."""
    stop, peak = threading.Event(), [0]
    service_cpu = service_usage()[1] if watch_service else 0
    if watch_service:
        threading.Thread(target=service_memory, args=(stop, peak), daemon=True).start()
    start = time.time()
    result = subprocess.run(["/usr/bin/time", "-l", *command], capture_output=True, text=True)
    seconds = time.time() - start
    stop.set()
    if result.returncode != 0:
        raise RuntimeError(f"{command[0]} failed: {result.stderr[-2000:]}")
    memory = int(re.search(r"(\d+)\s+maximum resident set size", result.stderr)[1])
    cpu = sum(float(x) for x in re.search(r"([\d.]+) user\s+([\d.]+) sys", result.stderr).groups())
    if watch_service:
        cpu += max(service_usage()[1] - service_cpu, 0)
    return result.stdout, seconds, cpu, memory, peak[0]


def transcribe(engine, wav, language, work):
    """-> (lines "[hh:mm:ss] text", seconds, cpu, memory, service memory)"""
    kind, *args = engine.split(":")
    if kind == "apple":
        out, *stats = run([args[0], "-t", wav, "--lang", {"ja": "ja-JP", "en": "en-US"}[language], "--timestamps", "--stdout"], watch_service=True)
        return out, *stats
    if kind == "whispercpp":
        base = os.path.join(work, "out")
        command = [args[0], "-m", args[1], "-l", language, "-f", wav, "-oj", "-of", base, "-np"]
        if len(args) > 2:
            command += ["--vad", "-vm", args[2]]
        _, *stats = run(command)
        segments = json.load(open(base + ".json", encoding="utf-8"))["transcription"]
        return "".join(f"{stamp(s['offsets']['from'] / 1000)} {s['text'].strip()}\n" for s in segments if s["text"].strip()), *stats
    if kind == "whisperkit":
        report = os.path.join(work, "report")
        os.makedirs(report, exist_ok=True)
        _, *stats = run([args[0], "transcribe", "--audio-path", wav, "--model-path", args[1], "--language", language, "--report", "--report-path", report])
        data = json.load(open(os.path.join(report, os.path.splitext(os.path.basename(wav))[0] + ".json"), encoding="utf-8"))
        clean = lambda t: re.sub(r"<\|[^|]*\|>", "", t).strip()
        return "".join(f"{stamp(s['start'])} {clean(s['text'])}\n" for s in data["segments"] if clean(s["text"])), *stats
    raise ValueError(engine)


def as_16k(path, work):
    out = os.path.join(work, os.path.splitext(os.path.basename(path))[0] + ".wav")
    # Float, so that very quiet speech is not also coarsened to a few bits.
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEF32@16000", "-c", "1", path, out], check=True)
    info = subprocess.run(["afinfo", out], capture_output=True, text=True).stdout
    return out, float(re.search(r"estimated duration: ([\d.]+)", info)[1])


def tests(speech):
    """(name, group, wav, language, reference text or None, sentence start times)"""
    items = []
    for file in sorted(os.listdir(speech)):
        if re.match(r"(ja|en)-[a-z]+\.json$", file):
            ref = json.load(open(os.path.join(speech, file), encoding="utf-8"))
            language = file[:2]
            joiner = "" if language == "ja" else " "
            items.append((file[:-5], "category", os.path.join(speech, file[:-5] + ".wav"), language,
                          joiner.join(s["text"] for s in ref["sentences"]), [s["start"] for s in ref["sentences"]]))
    conditions = os.path.join(speech, "conditions")
    ref = json.load(open(os.path.join(conditions, "reference.json"), encoding="utf-8"))
    for name in ("clean", "white-0dB", "pink-0dB", "reverb+pink-10dB", "quiet-60dB", "loud-clipped"):
        items.append((name, "condition", os.path.join(conditions, name + ".wav"), "ja", "".join(s["text"] for s in ref["sentences"]), None))
    meeting = os.path.join(speech, "meeting", "headset-overlap")
    turns = sorted(json.load(open(os.path.join(meeting, "reference.json"), encoding="utf-8"))["turns"], key=lambda t: t["start"])
    items.append(("overlapping-speech", "overlap", os.path.join(meeting, "mix.wav"), "ja", "".join(t["text"] for t in turns), None))
    for name in ("nothing-silence", "nothing-noise"):
        items.append((name, "nothing", os.path.join(speech, name + ".wav"), "ja", None, None))
    long_ref = json.load(open(os.path.join(speech, "long-ja-35min.json"), encoding="utf-8"))
    items.append(("long-ja-35min", "long", os.path.join(speech, "long-ja-35min.wav"), "ja", "".join(b["text"] for b in long_ref["blocks"]), None))
    return items


def nothing_files(speech):
    """Two minutes in which nobody speaks: digital silence, and quiet room noise."""
    rng = np.random.default_rng(11)
    n = 120 * te.RATE
    te.write_wav(os.path.join(speech, "nothing-silence.wav"), np.zeros(n, np.float32))
    white = rng.standard_normal(n)
    spectrum = np.fft.rfft(white); spectrum[1:] /= np.sqrt(np.arange(1, len(spectrum))); spectrum[0] = 0
    pink = np.fft.irfft(spectrum, n)
    te.write_wav(os.path.join(speech, "nothing-noise.wav"), (pink / np.sqrt(np.mean(pink ** 2)) * 10 ** (-40 / 20)).astype(np.float32))


def main(speech, out, engines):
    os.makedirs(out, exist_ok=True)
    if not os.path.exists(os.path.join(speech, "nothing-noise.wav")):
        nothing_files(speech)
    for name, engine in engines:
        work = os.path.join(out, name)
        os.makedirs(work, exist_ok=True)
        results = {}
        print(f"== {name}")
        for test, group, wav, language, reference, starts in tests(speech):
            audio, duration = as_16k(wav, work)
            text, seconds, cpu, memory, service = transcribe(engine, audio, language, work)
            os.remove(audio)
            open(os.path.join(work, test + ".txt"), "w", encoding="utf-8").write(text)
            lines = te.parse(os.path.join(work, test + ".txt"))
            hypothesis = ("" if language == "ja" else " ").join(t for _, t in lines)
            row = {"group": group, "seconds": round(seconds, 2), "duration": round(duration, 1), "rtf": round(seconds / duration, 4),
                   "cpu": round(cpu, 1), "memory_mb": round(memory / 1048576), "service_memory_mb": round(service / 1048576)}
            if reference is None:
                row["made_up_units"] = len(te.normalize_ja(hypothesis))
                row["text"] = hypothesis[:200]
            else:
                rate, units = te.error_rate(language, reference, hypothesis)
                row["error"] = round(rate * 100, 1)
                row["units"] = units
            if starts:
                times = [t for t, _ in lines if t is not None]
                if times:
                    errors = [min(abs(t - int(s)) for t in times) for s in starts]
                    row["timestamp_error_mean"] = round(sum(errors) / len(errors), 2)
                    row["timestamp_error_max"] = max(errors)
            results[test] = row
            shown = f"error {row['error']:5.1f}%" if "error" in row else f"made up {row['made_up_units']} units"
            print(f"{test:<20} {shown:<22} {seconds:6.1f} s  x{duration / seconds:6.1f}  cpu {cpu:6.1f} s  mem {row['memory_mb']} MB"
                  + (f" (+{row['service_memory_mb']} MB in the speech service)" if service else ""), flush=True)
        json.dump(results, open(os.path.join(out, name + ".json"), "w", encoding="utf-8"), ensure_ascii=False, indent=1)


if __name__ == "__main__":
    if len(sys.argv) < 4:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2], [a.split("=", 1) for a in sys.argv[3:]])
