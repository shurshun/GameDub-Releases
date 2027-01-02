"""Streaming English recognition and local Russian translation for Live AI."""
import json
import subprocess
import sys
from pathlib import Path
from time import monotonic as now

sys.path.insert(0, str(Path(__file__).resolve().parent))
import live
from translate import MODELS, WhisperModel, get_speech_timestamps, get_vad_model, np, re

ROOT = MODELS.parent / "071"


class ShortWhisper(WhisperModel):
    # All windows end before seven seconds, including speech padding.
    def encode(self, features):
        return super().encode(np.ascontiguousarray(features[..., :800]))


class Speech:
    def __init__(self):
        self.asr = ShortWhisper(str(ROOT/"small"), device="cpu", compute_type="int8",
                                cpu_threads=5, local_files_only=True)
        self.open_translator()
        get_vad_model()
        self.buf = np.empty(0, np.float32)
        self.total = 0
        self.first = True

    def open_translator(self):
        self.mt = subprocess.Popen([
            "/opt/homebrew/bin/uv","run","--offline","--no-project","--python",
            str(ROOT/"mt-env/bin/python"),"python","-I",str(Path(__file__).with_name("mt071.py"))
        ], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True, encoding="utf-8")
        if self.mt.stdout.readline().strip() != "ready":
            raise RuntimeError("Translation model unavailable")

    def translate(self, en):
        print(json.dumps(en),file=self.mt.stdin,flush=True)
        return json.loads(self.mt.stdout.readline())

    def feed(self, data, final=False):
        x = np.frombuffer(data,dtype="<i2").astype(np.float32)/32768
        self.total += len(x)
        self.buf = np.concatenate((self.buf,x))
        while len(self.buf)>=9600 or (final and len(self.buf)>=3):
            a = self.buf[:len(self.buf)//3*3].reshape(-1,3)
            y = np.column_stack((.75*a[:,0]+.25*a[:,1],.25*a[:,1]+.75*a[:,2])).ravel()
            spans = get_speech_timestamps(y,threshold=.25,min_speech_duration_ms=160,
                                          min_silence_duration_ms=260,speech_pad_ms=128)
            if not spans:
                self.buf = self.buf[-14400:]
                break
            start = max(0,spans[0]["start"]-3200)
            end = spans[0]["end"]
            for span in spans[1:]:
                if end-start >= 32000 or span["start"]-end > 9600:
                    break
                end = span["end"]
            # When a weak word gets isolated after a split, allow the next
            # clause to arrive instead of translating a tiny fragment alone.
            if not self.first and end-start < 28800:
                if not final and len(y)-start < 51200:
                    break
                if len(spans)>1 and spans[1]["start"]-end < 32000:
                    end = spans[1]["end"]
                elif not final and len(y)-end < 24000:
                    break
            if not final and end-start < 32000 and len(y)-end < 19200:
                break
            if not final and end >= len(y)-1600:
                # Short first clause, then give subsequent turns more context.
                horizon = 49600 if self.first else 80000
                if len(y)-start < horizon:
                    self.buf = self.buf[start*3//2:]
                    break
                lo = start + (33600 if self.first else 48000)
                frames = y[lo:start+horizon].reshape(-1,640)
                energy = np.mean(frames**2,axis=1)
                end = lo + int(energy.argmin())*640 + 320
            cut = now()
            ref = self.buf[start*3//2:end*3//2].copy()
            speech = np.pad(y[start:end], (2000,4800))
            self.buf = self.buf[end*3//2:]
            if len(ref)<9600:
                continue
            segments,_ = self.asr.transcribe(speech,language="en",beam_size=3,temperature=0,
                                              condition_on_previous_text=False)
            en = " ".join(s.text.strip() for s in segments if s.avg_logprob > -1.15).strip()
            asr = now()
            if not any(c.isalpha() for c in en) or re.fullmatch(r"(ha+h?|he+h?|ah|oh|hm+)[.! ]*",en,re.I):
                continue
            ru = self.translate(en)
            mt = now()
            if ru:
                self.first = False
                live.jobs.put((ref,en,ru,[self.total/24000,asr-cut,mt-asr],mt),timeout=3)


if __name__ == "__main__":
    live.mx.set_cache_limit(256 * 1024**2)
    live.main(Speech)
