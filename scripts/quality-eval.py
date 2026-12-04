#!/usr/bin/env python3
"""Experiments behind the v0.3.0 decisions: which preprocessing helps recognition, and how
a microphone/system pair should be transcribed. Uses the speech built by transcribe-eval.py.

  quality-eval.py conditions <speech-dir> <out-dir>     the same speech under difficult conditions
  quality-eval.py preprocess <out-dir> <meetrec>        CER for every condition x preprocessing step
  quality-eval.py meeting <corpus-file> <out-dir>       a two-source meeting (me / remote) with echo and overlap
  quality-eval.py meeting-long <out-dir> <variant> <minutes>   one variant repeated to a long call
  quality-eval.py meeting-check <variant-dir> <transcript>     scores a --speakers --timestamps transcript
  quality-eval.py meeting-score <out-dir> <old meetrec> <new meetrec> <meetrec-pack>
                                                        mixed recognition (0.2.0) against per-source recognition

Needs numpy and scipy. Preprocessing here is a prototype in Python; what was adopted is
reimplemented in Swift.
"""
import importlib.util, json, os, subprocess, sys, tempfile
import numpy as np
from scipy import signal

HERE = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("te", os.path.join(HERE, "transcribe-eval.py"))
te = importlib.util.module_from_spec(spec); spec.loader.exec_module(te)
RATE = te.RATE


def write_float_wav(path, samples, channels=1):
    """32-bit float WAV, so that very quiet conditions are not limited by 16-bit steps."""
    data = np.asarray(samples, dtype="<f4").tobytes()
    header = b"RIFF" + (36 + len(data)).to_bytes(4, "little") + b"WAVEfmt " + (16).to_bytes(4, "little")
    header += (3).to_bytes(2, "little") + channels.to_bytes(2, "little") + RATE.to_bytes(4, "little")
    header += (RATE * channels * 4).to_bytes(4, "little") + (channels * 4).to_bytes(2, "little") + (32).to_bytes(2, "little")
    open(path, "wb").write(header + b"data" + len(data).to_bytes(4, "little") + data)


def db(x):
    return 10 ** (x / 20)


def speech_power(x):
    active = x[np.abs(x) > 0.01 * np.max(np.abs(x))]
    return float(np.mean(active ** 2))


def load_set(speech_dir, names):
    """Concatenates corpus files into one clip with one reference."""
    audio, sentences, offset = [], [], 0.0
    for name in names:
        ref = json.load(open(os.path.join(speech_dir, name + ".json"), encoding="utf-8"))
        samples = te.read_wav(os.path.join(speech_dir, name + ".wav"))
        sentences += [{**s, "start": round(s["start"] + offset, 3)} for s in ref["sentences"]]
        audio.append(samples)
        offset += len(samples) / RATE
    return np.concatenate(audio), {"language": "ja-JP", "duration": offset, "sentences": sentences}


def noise_like(kind, n, rng):
    white = rng.standard_normal(n).astype(np.float32)
    if kind == "white":
        return white
    if kind == "pink":
        spectrum = np.fft.rfft(white)
        spectrum[1:] /= np.sqrt(np.arange(1, len(spectrum)))
        spectrum[0] = 0
        return np.fft.irfft(spectrum, n).astype(np.float32)
    if kind == "rumble":  # air conditioning, desk bumps: energy below 80 Hz
        sos = signal.butter(4, 80, "lowpass", fs=RATE, output="sos")
        return signal.sosfilt(sos, white).astype(np.float32)
    if kind == "hum":  # mains hum with harmonics
        t = np.arange(n) / RATE
        return sum(np.sin(2 * np.pi * 50 * k * t) / k for k in (1, 2, 3, 4)).astype(np.float32)
    raise ValueError(kind)


def with_noise(x, kind, snr, rng):
    noise = noise_like(kind, len(x), rng)
    return x + noise * np.sqrt(speech_power(x) / (np.mean(noise ** 2) * 10 ** (snr / 10)))


def reverb(x, rng, rt60=0.6):
    n = int(RATE * rt60)
    impulse = rng.standard_normal(n) * np.exp(-6.9 * np.arange(n) / n)
    impulse[0] = 4  # direct sound
    y = signal.fftconvolve(x, impulse)[:len(x)]
    return (y / np.max(np.abs(y)) * np.max(np.abs(x))).astype(np.float32)


def conditions(speech_dir, out_dir):
    os.makedirs(out_dir, exist_ok=True)
    x, ref = load_set(speech_dir, ["ja-business", "ja-conversation", "ja-daily", "ja-names"])
    json.dump(ref, open(os.path.join(out_dir, "reference.json"), "w", encoding="utf-8"), ensure_ascii=False, indent=1)
    rng = np.random.default_rng(3)
    peak = np.max(np.abs(x))
    made = {
        "clean": x,
        "quiet-30dB": x / peak * db(-30),
        "quiet-45dB": x / peak * db(-45),
        "quiet-60dB": x / peak * db(-60),
        "quiet-45dB+noise": with_noise(x, "pink", 15, rng) / peak * db(-45),
        "loud-clipped": np.clip(x / peak * db(18), -1, 1),
        "white-10dB": with_noise(x, "white", 10, rng),
        "white-0dB": with_noise(x, "white", 0, rng),
        "pink-5dB": with_noise(x, "pink", 5, rng),
        "pink-0dB": with_noise(x, "pink", 0, rng),
        "rumble--10dB": with_noise(x, "rumble", -10, rng),
        "hum--10dB": with_noise(x, "hum", -10, rng),
        "reverb": reverb(x, rng),
        "reverb+pink-10dB": with_noise(reverb(x, rng), "pink", 10, rng),
    }
    for name, samples in made.items():
        samples = np.asarray(samples, np.float32)
        # Louder than full scale would clip in any real recording.
        write_float_wav(os.path.join(out_dir, name + ".wav"), np.clip(samples, -1, 1))
    print(f"{len(made)} conditions, {ref['duration']:.0f} s each, in {out_dir}")


# --- preprocessing prototypes -------------------------------------------------------------

def peak_normalize(x):
    return x / max(np.max(np.abs(x)), 1e-9) * db(-3)


def rms_normalize(x):
    """Speech level to -23 dBFS, with a soft limiter instead of clipping."""
    y = x * np.sqrt(db(-23) ** 2 / max(speech_power(x), 1e-12))
    return np.tanh(y)


def compress(x, threshold=-35.0, ratio=4.0, attack=0.005, release=0.15):
    """Feed-forward compressor with make-up gain."""
    level = np.abs(x) + 1e-9
    a, r = np.exp(-1 / (RATE * attack)), np.exp(-1 / (RATE * release))
    envelope = np.empty_like(level)
    state = 0.0
    for i, v in enumerate(level):
        coefficient = a if v > state else r
        state = coefficient * state + (1 - coefficient) * v
        envelope[i] = state
    over = np.maximum(20 * np.log10(envelope) - threshold, 0)
    gain = db(-over * (1 - 1 / ratio))
    y = x * gain
    return y / max(np.max(np.abs(y)), 1e-9) * db(-3)


def highpass(x, cutoff=100):
    return signal.sosfilt(signal.butter(2, cutoff, "highpass", fs=RATE, output="sos"), x)


def denoise(x, reduction=1.0):
    """Spectral subtraction; the noise spectrum is the quietest tenth of the frames."""
    f, t, Z = signal.stft(x, fs=RATE, nperseg=1024, noverlap=768)
    magnitude = np.abs(Z)
    energy = magnitude.sum(axis=0)
    noise = magnitude[:, energy <= np.percentile(energy, 10)].mean(axis=1, keepdims=True)
    cleaned = np.maximum(magnitude - reduction * 1.5 * noise, 0.05 * magnitude)
    _, y = signal.istft(cleaned * np.exp(1j * np.angle(Z)), fs=RATE, nperseg=1024, noverlap=768)
    return y[:len(x)]


def gate(x, hang=0.3):
    """Energy VAD: everything that is not within `hang` seconds of speech becomes digital silence."""
    frame = RATE // 100
    n = len(x) // frame
    energy = np.sqrt(np.mean(x[:n * frame].reshape(n, frame) ** 2, axis=1)) + 1e-12
    floor = np.percentile(energy, 10)
    active = energy > max(floor * 3, np.max(energy) * 0.02)
    spread = int(hang * 100)
    active = np.convolve(active, np.ones(2 * spread + 1), "same") > 0
    return x[:n * frame] * np.repeat(active, frame)


STEPS = {
    "none": lambda x: x,
    "peak": peak_normalize,
    "rms": rms_normalize,
    "compress": compress,
    "highpass": highpass,
    "denoise": denoise,
    "gate": gate,
    "highpass+rms": lambda x: rms_normalize(highpass(x)),
    "denoise+rms": lambda x: rms_normalize(denoise(x)),
}


def read_float_wav(path):
    data = open(path, "rb").read()
    return np.frombuffer(data[44:], dtype="<f4")


def transcribe(meetrec, wav, extra=()):
    result = subprocess.run([meetrec, "-t", wav, "--stdout", *extra], capture_output=True, text=True)
    if result.returncode != 0:
        raise RuntimeError(result.stderr)
    return result.stdout


def preprocess(out_dir, meetrec):
    ref = json.load(open(os.path.join(out_dir, "reference.json"), encoding="utf-8"))
    reference = "".join(s["text"] for s in ref["sentences"])
    names = sorted(f[:-4] for f in os.listdir(out_dir) if f.endswith(".wav"))
    print("CER %, {} characters per cell".format(len(te.normalize_ja(reference))))
    print(f"{'condition':<20}" + "".join(f"{s:>14}" for s in STEPS))
    table = {}
    with tempfile.TemporaryDirectory() as tmp:
        for name in names:
            x = read_float_wav(os.path.join(out_dir, name + ".wav"))
            row = []
            for step, function in STEPS.items():
                path = os.path.join(tmp, "x.wav")
                write_float_wav(path, np.clip(np.asarray(function(x), np.float32), -1, 1))
                row.append(te.error_rate("ja", reference, transcribe(meetrec, path))[0] * 100)
            table[name] = row
            print(f"{name:<20}" + "".join(f"{v:>14.1f}" for v in row), flush=True)
    print(f"{'mean':<20}" + "".join(f"{np.mean([table[n][i] for n in names]):>14.1f}" for i in range(len(STEPS))))
    json.dump({"steps": list(STEPS), "cer": table}, open(os.path.join(out_dir, "preprocess.json"), "w"), indent=1)


# --- a meeting with two sources -----------------------------------------------------------

def room(x, rng, delay=0.012, rt60=0.35, level=-12.0):
    """What a microphone hears of the loudspeakers: delayed, coloured by the room, quieter."""
    n = int(RATE * rt60)
    impulse = np.zeros(int(RATE * delay) + n)
    impulse[int(RATE * delay):] = rng.standard_normal(n) * np.exp(-6.9 * np.arange(n) / n) * 0.3
    impulse[int(RATE * delay)] = 1
    y = signal.fftconvolve(x, impulse)[:len(x)]
    return (y * db(level) * np.sqrt(np.mean(x ** 2) / max(np.mean(y ** 2), 1e-12))).astype(np.float32)


def soft_clip(x, knee=0.8):
    """Same curve as meetrec's Mixer.softClip."""
    magnitude = np.abs(x)
    shaped = knee + (1 - knee) * np.tanh((magnitude - knee) / (1 - knee))
    return np.where(magnitude <= knee, x, np.sign(x) * shaped).astype(np.float32)


def meeting(corpus_file, out_dir):
    """Variants of one dialogue. Each has mic.wav (me, plus the remote side through the
    loudspeakers when there is bleed), system.wav (remote) and mix.wav (what 0.2.0 records)."""
    os.makedirs(out_dir, exist_ok=True)
    turns = [line.split("|", 2) for line in open(corpus_file, encoding="utf-8").read().splitlines() if line.strip()]
    clips = [te.synth(voice, text, os.path.join(out_dir, "tmp")) for _, voice, text in turns]
    for clip in clips:
        clip /= np.max(np.abs(clip)) * db(3)  # every voice peaks at -3 dBFS
    rng = np.random.default_rng(5)
    # overlap: seconds by which a turn starts before the previous one (by the other side) ends
    variants = {
        "headset": dict(overlap=0.0, bleed=None, mic_level=0),
        "headset-overlap": dict(overlap=1.5, bleed=None, mic_level=0),
        "headset-quietmic": dict(overlap=0.0, bleed=None, mic_level=-33),
        "speakers": dict(overlap=0.0, bleed=-12, mic_level=0),
        "speakers-loud": dict(overlap=0.0, bleed=0, mic_level=0),
        "speakers-overlap": dict(overlap=1.5, bleed=-12, mic_level=0),
        # Harder for an echo canceller: a loudspeaker that distorts, a room with noise, and
        # an echo path that changes during the call (volume turned up, laptop moved).
        "speakers-distorted": dict(overlap=0.0, bleed=-6, mic_level=0, distort=True),
        "speakers-noisy": dict(overlap=1.5, bleed=-12, mic_level=0, noise=-45),
        "speakers-moving": dict(overlap=0.0, bleed=-12, mic_level=0, moving=True),
        # The hardest for keeping the local voice: echo as loud as the voice, while both talk.
        "speakers-loud-overlap": dict(overlap=1.5, bleed=-3, mic_level=0),
        "speakers-equal-overlap": dict(overlap=1.5, bleed=0, mic_level=0),
        "speakers-quietmic": dict(overlap=0.0, bleed=-12, mic_level=-20),
        # The other side sits in noise (so the system audio is never silent).
        "speakers-remotenoise": dict(overlap=1.5, bleed=-12, mic_level=0, remote_noise=-40),
        # A loudspeaker that plays late (Bluetooth, AirPlay): 300 ms.
        "speakers-delayed": dict(overlap=0.0, bleed=-12, mic_level=0, delay=0.3),
    }
    for name, v in variants.items():
        position, starts = int(RATE * 0.5), []
        for index, (who, _, _) in enumerate(turns):
            if index and who != turns[index - 1][0] and v["overlap"]:
                position -= int(RATE * (0.6 + v["overlap"]))
            starts.append(position)
            position += len(clips[index]) + int(RATE * 0.6)
        length = position + RATE
        me, remote = np.zeros(length, np.float32), np.zeros(length, np.float32)
        for (who, _, _), clip, start in zip(turns, clips, starts):
            (me if who == "me" else remote)[start:start + len(clip)] += clip
        me = me * db(v["mic_level"])
        if v.get("remote_noise") is not None:
            noise = noise_like("pink", length, rng)
            remote = (remote + noise / np.sqrt(np.mean(noise ** 2)) * db(v["remote_noise"])).astype(np.float32)
        # A real microphone is never digitally silent.
        mic = me + rng.standard_normal(length).astype(np.float32) * db(-70)
        if v["bleed"] is not None:
            played = np.tanh(remote * 3) / 3 if v.get("distort") else remote
            echo = room(played, rng, delay=v.get("delay", 0.012), level=v["bleed"])
            if v.get("moving"):
                third = length // 3
                other = room(played, rng, delay=0.02, rt60=0.5, level=v["bleed"] + 6)
                echo = np.concatenate([echo[:third], other[third:2 * third], echo[2 * third:] * db(-6)])
            mic = mic + echo
        if v.get("noise") is not None:
            noise = noise_like("pink", length, rng)
            mic = mic + noise / np.sqrt(np.mean(noise ** 2)) * db(v["noise"])
        directory = os.path.join(out_dir, name)
        os.makedirs(directory, exist_ok=True)
        write_float_wav(os.path.join(directory, "mic.wav"), np.clip(mic, -1, 1))
        write_float_wav(os.path.join(directory, "system.wav"), remote)
        write_float_wav(os.path.join(directory, "mix.wav"), soft_clip(mic + remote))
        stereo = np.stack([np.clip(mic, -1, 1), remote], 1).reshape(-1)
        write_float_wav(os.path.join(directory, "sources.wav"), stereo, channels=2)
        reference = [{"who": who, "voice": voice, "text": text, "start": round(start / RATE, 3), "end": round((start + len(clip)) / RATE, 3)}
                     for (who, voice, text), clip, start in zip(turns, clips, starts)]
        json.dump({"language": "ja-JP", "duration": length / RATE, "turns": reference},
                  open(os.path.join(directory, "reference.json"), "w", encoding="utf-8"), ensure_ascii=False, indent=1)
        print(f"{name}: {length / RATE:.0f} s")


def meeting_long(out_dir, variant, minutes):
    """Repeats one variant until it is `minutes` long, as <variant>-<minutes>min."""
    source = os.path.join(out_dir, variant)
    reference = json.load(open(os.path.join(source, "reference.json"), encoding="utf-8"))
    repeats = int(np.ceil(float(minutes) * 60 / reference["duration"]))
    target = os.path.join(out_dir, f"{variant}-{minutes}min")
    os.makedirs(target, exist_ok=True)
    for name in ("mic", "system", "mix"):
        write_float_wav(os.path.join(target, name + ".wav"), np.tile(read_float_wav(os.path.join(source, name + ".wav")), repeats))
    turns = [{**t, "start": round(t["start"] + i * reference["duration"], 3), "end": round(t["end"] + i * reference["duration"], 3)}
             for i in range(repeats) for t in reference["turns"]]
    json.dump({"language": "ja-JP", "duration": reference["duration"] * repeats, "turns": turns},
              open(os.path.join(target, "reference.json"), "w", encoding="utf-8"), ensure_ascii=False)
    print(f"{target}: {reference['duration'] * repeats / 60:.1f} min")


def score_speakers(turns, transcript):
    """(CER of everything in time order, CER of me, CER of remote, lines on the wrong side, time order ok)
    for a transcript made with --speakers --timestamps.

    A line is on the wrong side when it resembles what the other side said around that time
    (at least 60% of its characters, in order) and resembles it more than what its own side
    said then. Lines both sides said at that time (greetings) cannot be told apart and are
    not counted; they still show up as insertions in the per-side CER."""
    import difflib, re
    turns = sorted(turns, key=lambda t: t["start"])
    text = lambda who: "".join(t["text"] for t in turns if who in (None, t["who"]))
    lines = [re.match(r"\[(\d+):(\d+):(\d+)\] (Me|Remote): (.*)", line) for line in transcript.splitlines()]
    assert all(lines), transcript[:300]
    said = lambda label: "".join(m[5] for m in lines if label in (None, m[4]))
    clean = lambda t: "".join(te.normalize_ja(t))
    times = [int(m[1]) * 3600 + int(m[2]) * 60 + int(m[3]) for m in lines]

    def resemblance(line, who, at):
        near = clean("".join(t["text"] for t in turns if t["who"] == who and t["end"] > at - 5 and t["start"] < at + 15))
        if not near:
            return 0
        return sum(b.size for b in difflib.SequenceMatcher(None, line, near, autojunk=False).get_matching_blocks()) / len(line)

    wrong = []
    for m, at in zip(lines, times):
        line = clean(m[5])
        own, other = ("me", "remote") if m[4] == "Me" else ("remote", "me")
        if len(line) >= 3 and resemblance(line, other, at) >= 0.6 and resemblance(line, other, at) > resemblance(line, own, at):
            wrong.append(m[0])
    rate = lambda ref, hyp: te.error_rate("ja", ref, hyp)[0] * 100
    return rate(text(None), said(None)), rate(text("me"), said("Me")), rate(text("remote"), said("Remote")), wrong, times == sorted(times)


def meeting_check(directory, transcript_file):
    turns = json.load(open(os.path.join(directory, "reference.json"), encoding="utf-8"))["turns"]
    everything, me, remote, wrong, ordered = score_speakers(turns, open(transcript_file, encoding="utf-8").read())
    print(f"CER all {everything:.1f}%, me {me:.1f}%, remote {remote:.1f}%; lines on the wrong side: {len(wrong)}; time order {'ok' if ordered else 'BROKEN'}")


def meeting_score(out_dir, old_meetrec, new_meetrec, pack):
    """0.2.0 (one mixed signal, no speakers) against 0.3.0 (a recording with separate
    sources, recognised per source). CER in percent."""
    print(f"{'variant':<20}{'0.2.0 all':>10}{'0.3.0 all':>10}{'me':>7}{'remote':>8}   lines given to the wrong side")
    rows = {}
    for name in sorted(os.listdir(out_dir)):
        directory = os.path.join(out_dir, name)
        if not os.path.isfile(os.path.join(directory, "reference.json")):
            continue
        turns = sorted(json.load(open(os.path.join(directory, "reference.json"), encoding="utf-8"))["turns"], key=lambda t: t["start"])
        recording = os.path.join(directory, "recording.m4a")
        if os.path.exists(recording):
            os.remove(recording)
        subprocess.run([pack, os.path.join(directory, "mic.wav"), os.path.join(directory, "system.wav"), recording], check=True)
        old = transcribe(old_meetrec, os.path.join(directory, "mix.wav"))
        everything, me, remote, wrong, _ = score_speakers(turns, transcribe(new_meetrec, recording, ["--speakers", "--timestamps"]))
        rows[name] = [te.error_rate("ja", "".join(t["text"] for t in turns), old)[0] * 100, everything, me, remote]
        print(f"{name:<20}{rows[name][0]:>10.1f}{rows[name][1]:>10.1f}{rows[name][2]:>7.1f}{rows[name][3]:>8.1f}   {len(wrong)}", flush=True)
    print(f"{'mean':<20}" + "".join(f"{np.mean([r[i] for r in rows.values()]):>{w}.1f}" for i, w in enumerate((10, 10, 7, 8))))


if __name__ == "__main__":
    commands = {"conditions": conditions, "preprocess": preprocess, "meeting": meeting, "meeting-score": meeting_score, "meeting-long": meeting_long, "meeting-check": meeting_check}
    if len(sys.argv) < 2 or sys.argv[1] not in commands:
        sys.exit(__doc__)
    commands[sys.argv[1]](*sys.argv[2:])
