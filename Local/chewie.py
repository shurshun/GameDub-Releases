"""Offline, line-delimited IPC. Audio is 16 kHz mono. No session media is saved."""
import base64
import io
import json
import os
import sys
from pathlib import Path
import numpy as np

ROOT = Path.cwd()


def pcm(raw):
    return np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768


def features(x):
    # 25 ms spectral windows, 10 ms hop. Log bands, invariant to input gain.
    if len(x) < 400:
        return np.empty((0, 24))
    frames = np.lib.stride_tricks.sliding_window_view(x, 400)[::160]
    rms = np.sqrt(np.mean(frames ** 2, axis=1))
    active = np.flatnonzero(rms > max(.004, rms.max() * .055))
    if not active.size:
        return np.empty((0, 24))
    frames = frames[active[0]:active[-1]+1]
    spec = abs(np.fft.rfft(frames * np.hanning(400), 512)) ** 2
    bands = np.add.reduceat(spec, np.geomspace(4, 224, 25).round().astype(int), axis=1)[:, :24]
    logs = np.log(bands + np.maximum(bands.max(axis=1, keepdims=True)*.00005, 1e-8))
    logs -= logs.mean(axis=1, keepdims=True)
    return logs / np.maximum(np.linalg.norm(logs, axis=1, keepdims=True), 1e-6)


class Wake:
    """Prefix-only dynamic time warping. Whisper is never used for the wake decision."""
    def __init__(self, pattern="wake*.pcm"):
        self.refs = [features(pcm(p.read_bytes())) for p in sorted(ROOT.glob(pattern))]
        if not self.refs or any(len(r) < 15 for r in self.refs):
            raise ValueError('wake templates missing')

    def score(self, x):
        sample = features(x[:16000])
        best = (1., 0)
        for ref in self.refs:
            rows, cols = len(ref), min(len(sample), int(len(ref)*1.45))
            if cols < rows * .72:
                continue
            costs = 1 - ref @ sample[:cols].T
            prev = np.full(cols+1, np.inf)
            prev[0] = 0
            for cost in costs:
                # Horizontal paths via cumulative minimum, with a warp penalty.
                step = cost + .08
                prefix = step.cumsum()
                take = np.minimum(prev[:-1], prev[1:]+.08) + cost
                prev[1:] = prefix + np.minimum.accumulate(take-prefix)
                prev[0] = np.inf
            j = int(rows * .72)
            end = j + np.argmin(prev[j:])
            best = min(best, (float(prev[end]/rows), int(end)))
        return best


def emit(state, **kw):
    print(json.dumps(dict(state=state, **kw), ensure_ascii=False), flush=True)


class Listener:
    def __init__(self, profile=None):
        self.wake, self.anti = Wake(), Wake("anti*.pcm")
        self.profile = profile
        self.base = self.wake.refs.copy()
        self.count = 0
        if profile and profile.exists():
            with np.load(profile, allow_pickle=False) as data:
                refs = [data[k] for k in data.files]
            if len(refs)>30 or any(r.ndim!=2 or r.shape[1]!=24 or not 18<=len(r)<=95 or not np.isfinite(r).all() for r in refs):
                raise ValueError("invalid voice profile")
            self.wake.refs.extend(refs)
            self.count = len(refs)
        self.calibrating = False
        self.reset()

    def reset(self):
        self.samples = []
        self.quiet = 0
        self.waiting = 0
        self.active = False

    def save(self, f):
        import tempfile
        if self.count >= 30:
            return
        if self.profile:
            self.profile.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            with tempfile.NamedTemporaryFile(dir=self.profile.parent, delete=False) as tmp:
                np.savez_compressed(tmp, *self.wake.refs[len(self.base):], f)
            os.replace(tmp.name, self.profile)
        self.wake.refs.append(f)
        self.count += 1

    def feed(self, x):

        # Audio is delivered in 20 ms blocks. Discard all audio before speech.
        loud = np.mean(x*x) > .000065
        if not loud and not self.samples:
            if self.waiting:
                self.waiting -= 1
                if not self.waiting:
                    emit("idle")
            return
        self.samples.append(x)
        self.quiet = 0 if loud else self.quiet+1
        n = len(self.samples)
        if not self.waiting and not self.calibrating and not self.active and (n in (25,36,48) or self.quiet == 10):
            audio = np.concatenate(self.samples)
            score, _ = self.wake.score(audio)
            if score < .205 and score + .025 < self.anti.score(audio)[0]:
                self.active = True
                emit("listening")
        if self.quiet < (18 if self.calibrating else 28) and n < 500:
            return
        audio = np.concatenate(self.samples)
        accepted, follow = self.active, bool(self.waiting)
        self.reset()
        if self.calibrating:
            f = features(audio)
            if 18 <= len(f) <= 95 and np.mean(abs(audio) >= .99) < .02 and self.anti.score(audio)[0] > min(.14, self.wake.score(audio)[0] + .025):
                self.save(f)
                if self.count >= 30:
                    self.calibrating = False
                emit("trained", text=str(self.count))
            else:
                emit("retry")
        elif accepted or follow:
            if accepted and len(features(audio)) < 68:
                self.waiting = 250
                emit("listening")
            else:
                return audio


def frame(msg):
    from PIL import Image
    b = base64.b64decode(msg['image'])
    if 'w' not in msg:
        return Image.open(io.BytesIO(b)).convert("RGB")
    w,h = msg["w"],msg["h"]
    size = w*h
    y = np.frombuffer(b[:size],np.uint8).reshape(h,w)
    uv = np.frombuffer(b[size:],np.uint8).reshape(2,h//2,w//2)
    u,v = uv.repeat(2,1).repeat(2,2).astype(np.float32)-128
    luma = (y.astype(np.float32)-16)*1.164
    rgb = np.stack([luma+1.596*v,luma-.392*u-.813*v,luma+2.017*u],axis=-1)
    return Image.fromarray(rgb.clip(0,255).astype(np.uint8))


def main():
    from mlx_vlm import load, stream_generate, apply_chat_template
    from faster_whisper import WhisperModel
    import mlx.core as mx
    import re
    mx.set_cache_limit(350*1024**2)
    model,processor = load(str(ROOT/'qwen'),trust_remote_code=False)
    asr = WhisperModel(str(ROOT/'whisper'),device='cpu',compute_type='int8',cpu_threads=4,local_files_only=True)
    listener = Listener(Path.home()/"Library/Application Support/GameDub/VoiceProfiles/chewie.npz")
    emit("ready",text=str(listener.count))
    pending = np.zeros(0,dtype=np.float32)
    blocked = False
    for line in sys.stdin.buffer:
        try:
            msg = json.loads(line)
            kind = msg["kind"]
            if kind in ("reset","train","activate","erase"):
                blocked = False
                pending = pending[:0]
                listener.reset()
                listener.calibrating = kind == "train"
                if kind == "activate":
                    listener.waiting = 250
                    emit("listening")
                if kind == "erase":
                    listener.profile.unlink(missing_ok=True)
                    listener.wake.refs = listener.base.copy()
                    listener.count = 0
                    emit("erased")
            elif kind == "mic" and not blocked:
                raw = base64.b64decode(msg["pcm"])
                x = np.frombuffer(raw,dtype="<f4") if msg.get("float") else pcm(raw)
                if msg["rate"] != 16000:
                    x = np.interp(np.arange(0,len(x),msg["rate"]/16000),np.arange(len(x)),x).astype(np.float32)
                pending = np.concatenate((pending,x))
                while len(pending) >= 320:
                    was_training = listener.calibrating
                    audio = listener.feed(pending[:320])
                    if was_training and not listener.calibrating:
                        blocked = True
                        break
                    pending = pending[320:]
                    if audio is None:
                        continue
                    blocked = True
                    emit("recognizing")
                    seg,_ = asr.transcribe(audio,language="ru",temperature=0,beam_size=2)
                    query = re.sub(r"^\s*чуви\b[\W_]*","",''.join(s.text for s in seg),flags=re.I).strip()
                    emit("query",text=query[:400])
                    break
            elif kind == "ask":
                blocked = True
                img = frame(msg)
                img.thumbnail((640,640))
                def unsure(reason):
                    buf = io.BytesIO()
                    img.save(buf,format="JPEG",quality=85)
                    emit("unsure",text=reason,jpeg=base64.b64encode(buf.getvalue()).decode())
                if msg.get("direct"):
                    unsure("Ответ ChatGPT недоступен.")
                    continue
                question = msg['text'][:400]
                scan = apply_chat_template(processor,model.config,
                    "Describe visible objects and their positions in one English sentence. Omit writing, names and guesses.",num_images=1)
                scene = "".join(t.text for t in stream_generate(model,processor,scan,image=[img],max_tokens=52,temperature=0)).strip()
                # A scene description alone cannot establish quest progression.
                objective = re.search(r'\b(куда|пройти|открыть|идти|нажать|маршрут|искать|найти|загадк\w*|что делать|что дальше)\b',question,re.I)
                evidence = re.search(r'\b(map|objective|quest|marker|instruction|prompt|journal|waypoint|hint)s?\b',scene,re.I)
                if objective and not evidence:
                    unsure("На кадре не вижу явной цели. Покажи карту, журнал или подсказку крупнее.")
                    continue
                scene = re.sub(r'"[^"]*"', '', scene)
                instruction = ("Ответь кратко по-русски по описанию кадра. Не выдумывай действий, названий и маршрутов. "
                  "Если ответа в описании нет, ответь только НЕТ. Игра: "+msg["game"][:120]+
                  ". Описание: "+scene+". Вопрос: "+question)
                prompt = apply_chat_template(processor,model.config,instruction,num_images=0)
                answer = "".join(t.text for t in stream_generate(model,processor,prompt,max_tokens=96,temperature=0)).strip()
                if len(answer)<18 or answer.upper().startswith("НЕТ") or re.search("не (знаю|могу|видно)",answer,re.I):
                    unsure("По этому кадру не могу определить цель. Покажи карту или журнал.")
                else:
                    emit("answer",text=answer)
        except Exception as e:
            emit("failed",text=type(e).__name__)


if __name__ == "__main__":
    main()
