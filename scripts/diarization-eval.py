#!/usr/bin/env python3
"""Builds and scores a test for telling several remote speakers apart (speaker diarization).

  diarization-eval.py build <out-dir>              one "system audio" signal with three synthetic voices
  diarization-eval.py score <out-dir> <segments.json>

`segments.json` is a list of {"start", "end", "speaker"} in seconds, whatever labels the tool
under test uses. The score is the share of speech time given to the wrong speaker under the
best one-to-one mapping of labels to voices, and the number of speakers found. Synthetic
voices differ far more clearly than people in one meeting do; a good score here is necessary,
not sufficient.
"""
import itertools, json, os, subprocess, sys, tempfile, wave
import numpy as np

RATE = 16_000
VOICES = ["Kyoko", "Reed (日本語（日本）)", "Sandy (日本語（日本）)"]
LINES = [
    "おはようございます。今日の定例を始めます。", "よろしくお願いします。先週の作業から報告します。", "資料は共有フォルダーに置いてあります。",
    "ありがとうございます。認証まわりの修正は終わりましたか。", "はい、昨日のうちにレビューまで終わっています。", "テスト環境への反映は今日の午後を予定しています。",
    "わかりました。来週のリリースに間に合いそうですね。", "一点だけ、負荷試験の結果がまだ出ていません。", "それは私のほうで明日までに確認します。",
    "お願いします。ほかに共有しておくことはありますか。", "監視のアラートが一件、誤検知でした。", "しきい値を見直しておきます。",
    "では今日はここまでにします。お疲れ様でした。", "お疲れ様でした。", "失礼します。",
]


def speak(voice, text):
    with tempfile.TemporaryDirectory() as d:
        path = os.path.join(d, "a.wav")
        subprocess.run(["say", "-v", voice, "-o", path, f"--data-format=LEI16@{RATE}", text], check=True, timeout=60)
        with wave.open(path) as w:
            return np.frombuffer(w.readframes(w.getnframes()), np.int16).astype(np.float32) / 32768


def build(out):
    os.makedirs(out, exist_ok=True)
    audio, turns, t = [np.zeros(RATE, np.float32)], [], 1.0
    for round_ in range(4):  # about four minutes
        for i, line in enumerate(LINES):
            who = (i + round_) % 3
            samples = speak(VOICES[who], line)
            turns.append({"start": round(t, 3), "end": round(t + len(samples) / RATE, 3), "speaker": who})
            gap = np.zeros(int(RATE * 0.6), np.float32)
            audio += [samples, gap]
            t += (len(samples) + len(gap)) / RATE
    signal = np.concatenate(audio)
    with wave.open(os.path.join(out, "remote.wav"), "wb") as w:
        w.setnchannels(1); w.setsampwidth(2); w.setframerate(RATE)
        w.writeframes((np.clip(signal, -1, 1) * 32767).astype(np.int16).tobytes())
    json.dump(turns, open(os.path.join(out, "reference.json"), "w"), indent=1)
    print(f"{out}/remote.wav: {len(signal) / RATE:.0f} s, {len(turns)} turns, 3 voices")


def score(out, segments_file):
    turns = json.load(open(os.path.join(out, "reference.json")))
    segments = json.load(open(segments_file))
    labels = sorted({s["speaker"] for s in segments})
    step = 0.01
    n = int(max(t["end"] for t in turns) / step) + 1
    truth = np.full(n, -1)
    for t in turns:
        truth[int(t["start"] / step):int(t["end"] / step)] = t["speaker"]
    found = np.full(n, -1)
    for s in segments:
        found[int(s["start"] / step):int(s["end"] / step)] = labels.index(s["speaker"])
    speech = truth >= 0
    overlap = np.array([[np.sum((truth == v) & (found == l)) for l in range(len(labels))] for v in range(3)])
    best = 0
    slots = list(range(len(labels))) + [None] * 3
    for mapping in set(itertools.permutations(slots, 3)):
        best = max(best, sum(overlap[v][l] for v, l in enumerate(mapping) if l is not None))
    print(f"speakers found: {len(labels)} (3 voices); speech given to the wrong or no speaker: {100 * (1 - best / speech.sum()):.1f}%; "
          f"labelled where nobody speaks: {np.sum(~speech & (found >= 0)) * step:.1f} s")


if __name__ == "__main__":
    {"build": build, "score": score}[sys.argv[1]](*sys.argv[2:])
