"""One offline session. Only stdin supplies source PCM and speaker references."""
import base64
import json
import os
from pathlib import Path
import queue
import re
import sys
import threading
from time import monotonic as now

wire = sys.stdout
sys.stdout = sys.stderr
sys.path.insert(0, str(Path(__file__).resolve().parent))
from translate import Interpreter, MODELS, np, get_speech_timestamps
import mlx.core as mx
from mlx_audio.tts.utils import load_model

lock = threading.Lock()
jobs = queue.Queue(3)


def emit(**event):
    with lock:
        print(json.dumps(event, ensure_ascii=False), file=wire, flush=True)


class Speech(Interpreter):
    def __init__(self):
        super().__init__()
        self.total = 0

    def feed(self, data, final=False):
        x = np.frombuffer(data, dtype="<i2").astype(np.float32)/32768
        self.total += len(x)
        self.buf = np.concatenate((self.buf, x))
        while len(self.buf) >= 9600 or (final and len(self.buf)):
            a = self.buf[:len(self.buf)//3*3].reshape(-1, 3)
            y = np.column_stack((.75*a[:,0]+.25*a[:,1], .25*a[:,1]+.75*a[:,2])).ravel()
            if not len(y):
                break
            spans = get_speech_timestamps(y, threshold=.25, min_speech_duration_ms=180,
                                          min_silence_duration_ms=390, speech_pad_ms=220)
            if not spans:
                self.buf = self.buf[-19200:]
                break
            start = max(0, spans[0]["start"]-4800)
            end = spans[0]["end"]
            for span in spans[1:]:
                if end-start >= 35200 or span["start"]-end > 12000:
                    break
                end = span["end"]
            if not final and end-start < 35200 and len(y)-end < 12000:
                break
            if not final and end >= len(y)-2400:
                if len(y)-start < 70400:
                    self.buf = self.buf[start*3//2:]
                    break
                # Bound lookahead on long turns. Cut at a low-energy point.
                rms = np.mean(y[start+41600:start+70400].reshape(-1,640)**2,axis=1)
                end = start+41600+int(rms.argmin())*640+320
            cut = now()
            ref = self.buf[start*3//2:end*3//2].copy()
            speech = np.pad(y[start:end],(2000,4800))
            self.buf = self.buf[end*3//2:]
            if len(ref)<9600:
                continue
            segments, _ = self.asr.transcribe(speech, language="en", beam_size=3,
                temperature=0, condition_on_previous_text=False)
            en = " ".join(s.text.strip() for s in segments if s.avg_logprob > -1.15).strip()
            asr = now()
            if not any(c.isalpha() for c in en):
                continue
            batch = [self.source.encode(s,out_type=str)+["</s>"] for s in re.split(r"(?<=[.?!])\s+",en)]
            results = self.mt.translate_batch(batch,beam_size=4,max_decoding_length=80)
            ru = " ".join(self.target.decode(r.hypotheses[0]).strip() for r in results)
            mt = now()
            if ru:
                jobs.put((ref,en,ru,[self.total/24000,asr-cut,mt-asr],mt),timeout=3)


def reader(engine):
    try:
        while chunk := sys.stdin.buffer.read(9600):
            engine.feed(chunk)
            emit(ack=len(chunk))
        engine.feed(b"",True)
        jobs.put(None,timeout=5)
    except Exception:
        emit(error="Ошибка распознавания или очередь переполнена")
        os._exit(1)


def main(factory=Speech, read_input=reader):
    timbre_only = "--timbre-only" in sys.argv[1:]
    engine = factory()
    model = load_model(str(MODELS.parent/"atlas/model"))
    assert model.sample_rate == 24000
    profiles = []
    mx.random.seed(42)
    threading.Thread(target=read_input,args=(engine,),daemon=True).start()
    emit(ready=True)
    while (job := jobs.get()) is not None:
        ref,en,ru,times,stamp = job
        start = now()
        if start-stamp > 8:
            emit(error="Синтез отстал от игры")
            return
        # Only session audio can populate the bounded speaker cache.
        audio = mx.array(ref)
        vector = np.array(model.extract_speaker_embedding(audio)).ravel()
        vector /= max(1e-8,np.linalg.norm(vector))
        scores = [float(vector @ p[0]) for p in profiles]
        best = max(scores,default=-1)
        if best >= .94:
            idx = scores.index(best)
            _,audio,prompt = profiles[idx]
        else:
            idx = len(profiles) if len(profiles)<12 else int(np.argmin(scores))
            # Without the transcript MLX uses the speaker embedding alone.
            prompt = None if timbre_only else en
            profiles[idx:idx+1] = [(vector,audio,prompt)]
        voice = now()
        first = True
        spoken = ru.replace("\u0301", "") if timbre_only else ru
        for part in model.generate(text=spoken, lang_code="russian", ref_audio=audio,
                ref_text=prompt, repetition_penalty=1.5 if timbre_only else 1.05,
                temperature=.65, top_k=30, stream=True,
                streaming_interval=.48, max_tokens=min(165, max(48, len(ru)*3))):
            samples = np.asarray(part.audio).ravel()
            if not len(samples):
                continue
            if first:
                active = np.flatnonzero(np.abs(samples)>.012)
                if not len(active):
                    continue
                samples = samples[max(0,active[0]-240):]
            raw = (np.clip(samples,-1,1)*30000).astype("<i2").tobytes()
            meta = dict(en=en,ru=ru,speaker=idx+1,score=best,
                        stages=times+[start-stamp,voice-start,now()-voice]) if first else {}
            emit(pcm=base64.b64encode(raw).decode(),**meta)
            first = False
        mx.clear_cache()
    emit(done=True)


if __name__ == "__main__":
    main()
