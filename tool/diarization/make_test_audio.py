#!/usr/bin/env python3
"""Builds a synthetic multi-speaker conversation (Windows only) for testing the
diarizer: Windows SAPI voices speak alternating lines, with short gaps and a
little overlap, written as 16 kHz mono 16-bit WAV.

    python -P tool/diarization/make_test_audio.py --out conversation.wav [--turns 24]

Real recordings are better, but the repo has none with several speakers, and
the segmentation/embedding parity tests only need audio that exercises the
speech paths of the networks.
"""
import argparse
import os
import subprocess
import tempfile

import numpy as np
import soundfile as sf

VOICES = ["Microsoft David Desktop", "Microsoft Zira Desktop", "Microsoft Hedda Desktop",
          "Microsoft Hortense Desktop"]
LINES_EN = [
    "Good morning everyone, thanks for joining the call on short notice.",
    "No problem at all. I wanted to go through the plan for the next release.",
    "Before that, can we agree on who is taking notes today?",
    "I will do it, but please speak one at a time so that I can keep up.",
    "The main risk is the speaker recognition model, because it has to run on the phone.",
    "Right, and the file size matters a lot for the people installing from the free store.",
    "We could convert both networks to a smaller format and drop the heavy runtime.",
    "That sounds good to me, as long as the results stay the same as before.",
    "I will compare the numbers against the reference implementation tomorrow morning.",
    "Perfect. Then let us meet again on Friday to look at the timings together.",
]
LINES_OTHER = {
    "Microsoft Hedda Desktop": "Guten Tag, ich habe die Zahlen von gestern noch einmal geprüft und alles passt.",
    "Microsoft Hortense Desktop": "Bonjour à tous, je vous propose de commencer par les résultats de la semaine.",
}


def speak(voice, text, path):
    ps = ("Add-Type -AssemblyName System.Speech;"
          "$s = New-Object System.Speech.Synthesis.SpeechSynthesizer;"
          "$s.SelectVoice('%s');"
          "$f = New-Object System.Speech.AudioFormat.SpeechAudioFormatInfo(16000, 'Sixteen', 'Mono');"
          "$s.SetOutputToWaveFile('%s', $f);"
          "$s.Speak('%s'); $s.Dispose()" % (voice, path, text.replace("'", "''")))
    subprocess.run(["powershell", "-NoProfile", "-Command", ps], check=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--turns", type=int, default=24)
    ap.add_argument("--speakers", type=int, default=4)
    a = ap.parse_args()
    rng = np.random.default_rng(1)
    voices = VOICES[:a.speakers]
    tmp = tempfile.mkdtemp(prefix="diar_tts_")
    out = np.zeros(0, np.float32)
    truth = []
    for t in range(a.turns):
        v = voices[(t * 7 + t // 3) % len(voices)] if t else voices[0]
        text = LINES_OTHER.get(v, LINES_EN[t % len(LINES_EN)]) if t % 5 == 4 else LINES_EN[t % len(LINES_EN)]
        p = os.path.join(tmp, "u%02d.wav" % t)
        speak(v, text, p)
        x, sr = sf.read(p, dtype="float32")
        assert sr == 16000
        gap = int(rng.uniform(0.2, 0.9) * 16000)
        overlap = int(0.25 * 16000) if (t % 6 == 5 and len(out) > 16000) else 0
        start = len(out) - overlap + (0 if overlap else gap)
        if start + len(x) > len(out):
            out = np.pad(out, (0, start + len(x) - len(out)))
        out[start:start + len(x)] += x
        truth.append((start / 16000, (start + len(x)) / 16000, voices.index(v)))
    sf.write(a.out, out, 16000, subtype="PCM_16")
    with open(os.path.splitext(a.out)[0] + ".truth.txt", "w") as f:
        for s, e, v in truth:
            f.write("%.2f %.2f speaker%d\n" % (s, e, v))
    print("wrote", a.out, "%.1f s" % (len(out) / 16000))


if __name__ == "__main__":
    main()
