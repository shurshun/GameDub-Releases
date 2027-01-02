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
        return min(self.distances(features(x[:16000])),default=(1.,0))

    def distances(self, sample, references=None):
        for ref in (self.refs if references is None else references):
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
            yield float(prev[end]/rows), int(end)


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
        self.noise = 0.0009
        self.calibrating = False
        self.reset()

    def reset(self):
        self.samples = []
        self.lead = []
        self.onset = 0
        self.quiet = 0
        self.levels = []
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

    def detect(self):
        # Search multiple possible starts. A cough or another word may precede
        # the wake word without the long silence needed to end a question.
        audio = np.concatenate(self.samples)
        audio *= np.clip(.35 / max(.001,float(np.max(abs(audio)))),1,32)
        sample = features(audio)
        if len(sample) < 15:
            return
        starts = [0]
        if len(sample) >= 48:
            starts.extend(range(max(8,len(sample)-54),len(sample)-26,10))
        best = 1.
        for start in starts:
            window = sample[start:]
            distances = sorted(self.wake.distances(window))
            if not distances:
                continue
            score, end = distances[0]
            best = min(score,best)
            if score > .23:
                continue
            anti = min(self.anti.distances(window),default=(0.,0))[0]
            # One atypical enrollment must not activate the microphone.
            if self.count >= 5:
                agreed = len(distances) >= 4 and distances[3][0] < .18
                match = agreed and score < .16 and score+.05 < anti
                if not match:
                    # Keep the factory templates independent of personal outliers.
                    factory = min(self.wake.distances(window,self.base),default=(1.,0))[0]
                    match = factory < .17 and factory+.04 < anti
            else:
                match = score < .17 and score+.04 < anti
            if match:
                self.active = True
                self.onset = start//2
                emit("listening")
                break
        emit("match",text=str(round(best,3)))

    def feed(self, x):

        # Audio is delivered in 20 ms blocks. Discard all audio before speech.
        rms = float(np.sqrt(np.mean(x*x)))
        loud = rms > max(.0012, min(.009, self.noise * 2.6))
        if not loud and not self.samples:
            self.noise = .94*self.noise + .06*rms
            self.lead = (self.lead + [x.copy()])[-3:]
            if self.waiting:
                self.waiting -= 1
                if not self.waiting:
                    emit("idle")
            return
        if not self.samples:
            self.samples.extend(self.lead)
        self.samples.append(x.copy())
        self.levels.append(rms)
        if self.waiting and len(self.levels) == 20:
            # A steady noise floor is not the beginning of a follow-up.
            floor = sum(self.levels) / len(self.levels)
            if floor and max(self.levels) < floor*1.3 and min(self.levels) > floor*.7:
                self.noise = floor
                self.samples.clear()
                self.levels.clear()
                self.quiet = 0
                self.waiting = max(0,self.waiting-20)
                if not self.waiting:
                    emit("idle")
                return
        self.quiet = 0 if loud else self.quiet+1
        n = len(self.samples)
        if not self.waiting and not self.calibrating and not self.active and (n in (22,31,40,49,58) or self.quiet == 10):
            self.detect()
        if not (self.active or self.waiting or self.calibrating) and n >= 60:
            # Continuous background noise should not mask the next ten seconds.
            self.noise = max(.0004,float(np.percentile([np.sqrt(np.mean(v*v)) for v in self.samples],20)))
            self.samples = self.samples[-30:]
            self.levels = self.levels[-30:]
            self.quiet = 0
            return
        # Only shorten a confirmed question. Keep the detector's lookahead
        # and training windows unchanged. One frame is 20 ms.
        question = self.active or self.waiting
        limit = 18 if self.calibrating else (14 if question else 28)
        if n < 500 and self.quiet < limit:
            if not question or len(self.levels) < 20:
                return
            # A steady background above the onset threshold otherwise keeps
            # resetting quiet. Require contrast with speech and low variation.
            tail = self.levels[-14:]
            floor = sum(tail) / len(tail)
            if (floor > .012 or max(self.levels[:-14]) < 5 * floor
                    or max(tail) > 1.30 * floor or min(tail) < .70 * floor):
                return
            self.noise = max(.0004, floor)
        audio = np.concatenate(self.samples[self.onset:])
        self.tail_ms = 0 if n >= 500 else limit * 20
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
    import wave
    listener = Listener(Path.home()/"Library/Application Support/GameDub/VoiceProfiles/chewie.npz")
    emit("ready",text=str(listener.count))
    pending = np.zeros(0,dtype=np.float32)
    measured = 0
    peak = 0.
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
                measured += len(x)
                peak = max(peak,float(np.max(abs(x),initial=0)))
                if measured >= 3200:
                    emit("meter",text=str(round(peak,5)))
                    measured = 0
                    peak = 0.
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
                    wav = io.BytesIO()
                    with wave.open(wav, "wb") as out:
                        out.setparams((1,2,16000,0,"NONE",""))
                        out.writeframes((np.clip(audio,-1,1)*32767).astype("<i2").tobytes())
                    emit("voice",tail=str(listener.tail_ms),wav=base64.b64encode(wav.getvalue()).decode())
                    break
            elif kind == "frame":
                blocked = True
                img = frame(msg)
                img.thumbnail((960,960))
                buf = io.BytesIO()
                img.save(buf,format="JPEG",quality=85)
                previous = ""
                if "previous" in msg:
                    before = frame(msg["previous"])
                    before.thumbnail((960,960))
                    old = io.BytesIO()
                    before.save(old,format="JPEG",quality=85)
                    previous = base64.b64encode(old.getvalue()).decode()
                emit("frame",jpeg=base64.b64encode(buf.getvalue()).decode(),previous=previous)
        except Exception as e:
            emit("failed",text=type(e).__name__)


if __name__ == "__main__":
    main()
