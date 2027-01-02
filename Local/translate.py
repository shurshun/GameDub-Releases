"""Local streaming bridge: PCM16 mono 24 kHz in, JSON lines out."""
import base64
import json
import re
from pathlib import Path
import subprocess
import sys
import tempfile
import wave

import ctranslate2
import numpy as np
import sentencepiece
from faster_whisper import WhisperModel
from faster_whisper.vad import get_speech_timestamps, get_vad_model

MODELS = Path(__file__).resolve().parents[1] / ".local/translator"


def emit(**event):
    print(json.dumps(event, ensure_ascii=False), flush=True)


def milena(text):
    with tempfile.TemporaryDirectory(prefix="GameVoice-") as directory:
        path = Path(directory) / "voice.wav"
        subprocess.run(["/usr/bin/say", "-v", "Milena", "-r", "195", "-o", str(path),
                        "--file-format=WAVE", "--data-format=LEI16@24000"],
                       input=text.encode(), check=True, timeout=10)
        with wave.open(str(path), "rb") as f:
            if (f.getframerate(), f.getsampwidth(), f.getnchannels()) != (24000, 2, 1):
                raise ValueError("Unexpected voice format")
            samples = np.frombuffer(f.readframes(f.getnframes()), dtype="<i2")
    active = np.flatnonzero(np.abs(samples.astype(np.int32)) > 220)
    if not len(active):
        raise ValueError("Silent voice")
    return samples[max(0, active[0]-480):active[-1]+2400].tobytes()


class Interpreter:
    def __init__(self):
        self.asr = WhisperModel(str(MODELS/"whisper"), device="cpu", compute_type="int8",
                                cpu_threads=4, local_files_only=True)
        self.mt = ctranslate2.Translator(str(MODELS/"mt"), device="cpu", compute_type="int8", intra_threads=4)
        self.source = sentencepiece.SentencePieceProcessor(model_file=str(MODELS/"mt/source.spm"))
        self.target = sentencepiece.SentencePieceProcessor(model_file=str(MODELS/"mt/target.spm"))
        get_vad_model()
        self.buf = np.empty(0, np.float32)

    def interpret(self, samples):
        segments, _ = self.asr.transcribe(samples, language="en", beam_size=5, temperature=0,
                                          condition_on_previous_text=False, without_timestamps=False)
        en = " ".join(s.text.strip() for s in segments if s.avg_logprob > -1.2).strip()
        if not en or not any(ch.isalpha() for ch in en):
            return
        phrases = re.split(r"(?<=[.?!])\s+", en)
        batch = [self.source.encode(s, out_type=str) + ["</s>"] for s in phrases]
        results = self.mt.translate_batch(batch, beam_size=4, max_decoding_length=128)
        ru = " ".join(self.target.decode(r.hypotheses[0]).strip() for r in results)
        if ru:
            emit(en=en, ru=ru, pcm=base64.b64encode(milena(ru)).decode("ascii"))

    def feed(self, data, final=False):
        x = np.frombuffer(data, dtype="<i2").astype(np.float32) / 32768
        # Input frames contain 4800 samples, except the last one.
        x = x[:len(x)//3*3].reshape(-1, 3)
        y = np.column_stack((.75*x[:, 0]+.25*x[:, 1], .25*x[:, 1]+.75*x[:, 2])).ravel()
        self.buf = np.concatenate((self.buf, y))
        while len(self.buf) >= 6400 or (final and len(self.buf)):
            ranges = get_speech_timestamps(self.buf, threshold=.24, min_speech_duration_ms=160,
                                           min_silence_duration_ms=420, speech_pad_ms=200)
            if not ranges:
                self.buf = self.buf[-32000:] if not final else self.buf[:0]
                break
            start = max(0, ranges[0]["start"] - 24000)
            if start:
                self.buf = self.buf[start:]
            end = ranges[0]["end"] - start
            if not final and end >= len(self.buf) - 3000:
                if len(self.buf) < 112000:
                    break
                # Prefer an acoustic pause to cutting at a fixed word boundary.
                energy = np.mean(self.buf[64000:112000].reshape(-1, 640)**2, axis=1)
                end = 64000 + int(energy.argmin())*640 + 320
            self.interpret(np.pad(self.buf[:end], (1600, 4800)))
            self.buf = self.buf[end:]


if __name__ == "__main__":
    engine = Interpreter()
    emit(ready=True)
    while data := sys.stdin.buffer.read(9600):
        engine.feed(data)
        emit(ack=len(data))
    engine.feed(b"", final=True)
    emit(done=True)
