#!/usr/bin/env python3
"""Builds speech with a known transcript using macOS `say`, and scores meetrec's output against it.

  transcribe-eval.py build <corpus-dir> <out-dir>      one WAV + JSON reference per corpus file
  transcribe-eval.py variants <wav> <out-dir>          the same speech in other formats, rates and noise levels
  transcribe-eval.py long <out-dir> <minutes> <lang>   one long WAV made of repeated corpus blocks
  transcribe-eval.py score <ref.json> <transcript.txt> CER (ja) or WER (en), and timestamp error if present
  transcribe-eval.py score-long <ref.json> <transcript.txt>   per-block error, to find dropped or repeated parts

Needs numpy. References are the text given to `say`, so they include its reading mistakes.
"""
import json, os, re, subprocess, sys, unicodedata, wave
import numpy as np

RATE = 48000
GAP = 0.7  # seconds of silence between sentences


def synth(voice, text, tmp):
    aiff, wav = tmp + ".aiff", tmp + ".wav"
    subprocess.run(["say", "-v", voice, "-o", aiff, text], check=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", f"LEI16@{RATE}", "-c", "1", aiff, wav], check=True)
    samples = read_wav(wav)
    os.remove(aiff), os.remove(wav)
    return samples


def read_wav(path):
    """16-bit PCM samples of the file's data chunk. (The wave module rejects the extensible header afconvert writes.)"""
    with open(path, "rb") as f:
        data = f.read()
    assert data[:4] == b"RIFF" and data[8:12] == b"WAVE", f"not a WAV file: {path}"
    position = 12
    while position + 8 <= len(data):
        size = int.from_bytes(data[position + 4:position + 8], "little")
        if data[position:position + 4] == b"data":
            body = data[position + 8:position + 8 + size]
            return np.frombuffer(body[:len(body) // 2 * 2], dtype=np.int16).astype(np.float32) / 32768
        position += 8 + size + (size & 1)
    raise ValueError(f"no data chunk in {path}")


def write_wav(path, samples, rate=RATE, channels=1):
    with wave.open(path, "wb") as w:
        w.setnchannels(channels), w.setsampwidth(2), w.setframerate(rate)
        w.writeframes((np.clip(samples, -1, 1) * 32767).astype(np.int16).tobytes())


def build_one(corpus_file, out_dir):
    name = os.path.splitext(os.path.basename(corpus_file))[0]
    lang = "ja-JP" if name.startswith("ja") else "en-US"
    default_voice = "Kyoko" if lang == "ja-JP" else "Samantha"
    audio, sentences = [np.zeros(int(RATE * 0.5), np.float32)], []
    for line in open(corpus_file, encoding="utf-8").read().splitlines():
        if not line.strip():
            continue
        voice, text = line.split("|", 1) if "|" in line else (default_voice, line)
        start = sum(len(a) for a in audio) / RATE
        audio.append(synth(voice, text, os.path.join(out_dir, "tmp-" + name)))
        audio.append(np.zeros(int(RATE * GAP), np.float32))
        sentences.append({"start": round(start, 3), "text": text, "voice": voice})
    samples = np.concatenate(audio)
    write_wav(os.path.join(out_dir, name + ".wav"), samples)
    json.dump({"language": lang, "duration": len(samples) / RATE, "sentences": sentences},
              open(os.path.join(out_dir, name + ".json"), "w", encoding="utf-8"), ensure_ascii=False, indent=1)
    print(f"{name}: {len(sentences)} sentences, {len(samples) / RATE:.1f} s")


def build(corpus_dir, out_dir):
    os.makedirs(out_dir, exist_ok=True)
    for file in sorted(os.listdir(corpus_dir)):
        if file.endswith(".txt"):
            build_one(os.path.join(corpus_dir, file), out_dir)


def variants(wav, out_dir):
    os.makedirs(out_dir, exist_ok=True)
    mono = read_wav(wav)
    base = os.path.join(out_dir, os.path.splitext(os.path.basename(wav))[0])
    convert = lambda args, src, dst: subprocess.run(["afconvert", *args, src, dst], check=True)
    for rate in (8000, 16000, 22050, 44100):
        convert(["-f", "WAVE", "-d", f"LEI16@{rate}"], wav, f"{base}-{rate}.wav")
    silence = np.zeros_like(mono)
    write_wav(f"{base}-stereo.wav", np.stack([mono, mono], 1).reshape(-1), channels=2)
    write_wav(f"{base}-rightonly.wav", np.stack([silence, mono], 1).reshape(-1), channels=2)
    # What meetrec itself records: 48 kHz stereo AAC in M4A.
    convert(["-f", "m4af", "-d", "aac", "-b", "128000"], f"{base}-stereo.wav", f"{base}-meetrec-like.m4a")
    convert(["-f", "caff", "-d", "alac"], wav, f"{base}-alac.caf")
    convert(["-f", "flac", "-d", "flac"], wav, f"{base}.flac")
    convert(["-f", "AIFF", "-d", "BEI16@44100"], wav, f"{base}.aiff")
    rng = np.random.default_rng(1)
    power = float(np.mean(mono[np.abs(mono) > 0.01] ** 2))
    for snr in (20, 10, 0):
        noise = rng.standard_normal(len(mono)).astype(np.float32) * np.sqrt(power / 10 ** (snr / 10))
        write_wav(f"{base}-noise{snr}db.wav", mono + noise)
    print("variants written to", out_dir)


def long(out_dir, minutes, lang):
    prefix = lang[:2]
    names = sorted(f[:-5] for f in os.listdir(out_dir) if f.startswith(prefix + "-") and f.endswith(".json"))
    blocks = [(json.load(open(os.path.join(out_dir, n + ".json"), encoding="utf-8")), read_wav(os.path.join(out_dir, n + ".wav"))) for n in names]
    target, total, index, reference = minutes * 60 * RATE, 0, 0, []
    path = os.path.join(out_dir, f"long-{prefix}-{minutes}min.wav")
    with wave.open(path, "wb") as w:
        w.setnchannels(1), w.setsampwidth(2), w.setframerate(RATE)
        while total < target:
            ref, samples = blocks[index % len(blocks)]
            reference.append({"start": total / RATE, "end": (total + len(samples)) / RATE,
                              "text": "".join(s["text"] for s in ref["sentences"]) if prefix == "ja" else " ".join(s["text"] for s in ref["sentences"])})
            w.writeframes((samples * 32767).astype(np.int16).tobytes())
            total += len(samples)
            index += 1
    json.dump({"language": lang, "duration": total / RATE, "blocks": reference},
              open(path[:-4] + ".json", "w", encoding="utf-8"), ensure_ascii=False)
    print(f"{path}: {total / RATE / 60:.1f} min, {len(reference)} blocks")


def normalize_ja(text):
    text = unicodedata.normalize("NFKC", text)
    return [c for c in text if unicodedata.category(c)[0] in "LN"]


def normalize_en(text):
    text = unicodedata.normalize("NFKC", text).lower().replace("’", "'")
    return re.sub(r"[^a-z0-9' ]+", " ", re.sub(r"(?<=\d)[,.:](?=\d)", "", text)).split()


def distance(a, b):
    """Edit distance, one numpy row per reference unit so an hour of text takes seconds."""
    codes = {u: i for i, u in enumerate(set(a) | set(b))}
    a, b = np.array([codes[u] for u in a]), np.array([codes[u] for u in b])
    offsets = np.arange(len(b) + 1)
    previous = offsets.copy()
    for i, x in enumerate(a, 1):
        current = np.empty_like(previous)
        current[0] = i
        current[1:] = np.minimum(previous[1:] + 1, previous[:-1] + (b != x))
        # Insertions depend on the cell to the left: a running minimum resolves the whole row at once.
        previous = np.minimum.accumulate(current - offsets) + offsets
    return int(previous[-1])


def error_rate(language, reference, hypothesis):
    norm = normalize_ja if language.startswith("ja") else normalize_en
    ref, hyp = norm(reference), norm(hypothesis)
    return distance(ref, hyp) / max(len(ref), 1), len(ref)


STAMP = re.compile(r"^\[(\d+):(\d\d):(\d\d)\] (.*)$")


def parse(path):
    lines = []
    for line in open(path, encoding="utf-8").read().splitlines():
        m = STAMP.match(line)
        lines.append((int(m[1]) * 3600 + int(m[2]) * 60 + int(m[3]), m[4]) if m else (None, line))
    return lines


def score(ref_path, hyp_path):
    ref = json.load(open(ref_path, encoding="utf-8"))
    lines = parse(hyp_path)
    joiner = "" if ref["language"].startswith("ja") else " "
    rate, units = error_rate(ref["language"], joiner.join(s["text"] for s in ref["sentences"]), joiner.join(t for _, t in lines))
    metric = "CER" if ref["language"].startswith("ja") else "WER"
    out = f"{metric} {rate * 100:.1f}% ({units} units, {len(lines)} lines for {len(ref['sentences'])} sentences)"
    times = [t for t, _ in lines if t is not None]
    if times:
        # Printed times are whole seconds, so up to 1 s of the error is rounding.
        errors = [min(abs(t - int(s["start"])) for t in times) for s in ref["sentences"]]
        out += f"; timestamp error max {max(errors)} s, mean {sum(errors) / len(errors):.2f} s"
    print(out)


def score_long(ref_path, hyp_path):
    ref = json.load(open(ref_path, encoding="utf-8"))
    lines = parse(hyp_path)
    assert lines and all(t is not None for t, _ in lines), "score-long needs a non-empty transcript made with --timestamps"
    times = [t for t, _ in lines]
    language = ref["language"]
    joiner = "" if language.startswith("ja") else " "
    norm = normalize_ja if language.startswith("ja") else normalize_en
    rate, units = error_rate(language, joiner.join(b["text"] for b in ref["blocks"]), joiner.join(t for _, t in lines))
    metric = "CER" if language.startswith("ja") else "WER"
    print(f"{metric} {rate * 100:.1f}% over the whole file ({units} units, {len(lines)} lines, {len(ref['blocks'])} blocks); "
          f"time order {'ok' if times == sorted(times) else 'BROKEN'}; last line at {times[-1]} s of {ref['duration']:.0f} s")
    # A dropped or repeated stretch shows up as a block whose own lines are far from its text.
    # Printed times are whole seconds and a sentence can merge into the previous block's
    # last line, so a block boundary costs a few percent here; the whole-file rate does not.
    rates = [error_rate(language, block["text"], joiner.join(t for at, t in lines if block["start"] - 1 <= at < block["end"] - 1))[0]
             for block in ref["blocks"]]
    suspicious = [i for i, r in enumerate(rates) if r > 0.5]
    # The engine itself loses the start of a sentence here and there in long audio (the same
    # text comes out of Apple's own file API), and one block of the corpus mixes in English.
    # A reader that dropped or repeated audio would hit far more than one block in twenty.
    verdict = "few" if len(suspicious) <= len(rates) / 20 else "MANY"
    print(f"  per block: median {np.median(rates) * 100:.1f}%, max {max(rates) * 100:.1f}%, first {rates[0] * 100:.1f}%, "
          f"last {rates[-1] * 100:.1f}%; blocks over 50%: {suspicious or 'none'} ({verdict})")


if __name__ == "__main__":
    commands = {"build": build, "variants": variants, "score": score, "score-long": score_long,
                "long": lambda out, minutes, lang: long(out, int(minutes), lang)}
    if len(sys.argv) < 2 or sys.argv[1] not in commands:
        sys.exit(__doc__)
    commands[sys.argv[1]](*sys.argv[2:])
