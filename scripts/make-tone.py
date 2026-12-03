#!/usr/bin/env python3
"""Writes a 48 kHz stereo 16-bit WAV test tone: make-tone.py <out.wav> <Hz> <seconds> [amplitude]"""
import math, struct, sys, wave

path, frequency, seconds = sys.argv[1], float(sys.argv[2]), float(sys.argv[3])
amplitude = float(sys.argv[4]) if len(sys.argv) > 4 else 0.25
rate = 48000
with wave.open(path, "wb") as out:
    out.setnchannels(2)
    out.setsampwidth(2)
    out.setframerate(rate)
    frames = bytearray()
    for n in range(int(rate * seconds)):
        value = int(32767 * amplitude * math.sin(2 * math.pi * frequency * n / rate))
        frames += struct.pack("<hh", value, value)
    out.writeframes(bytes(frames))
