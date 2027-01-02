"""Offline speech worker. Only the installed local voice library supplies references."""
import base64
import json
from pathlib import Path
import re
import sys
import time

import mlx.core as mx
from mlx_audio.tts.utils import load_model
import numpy as np
from scipy.signal import resample_poly

ROOT = Path.cwd()
def emit(**msg):
    print(json.dumps(msg), flush=True)


def render(model, job):
    text = job["text"]
    if not text.strip() or len(text) > 600:
        raise ValueError("Invalid request")
    opts = dict(instruct=job["style"])
    if job.get("reference"):
        opts["ref_audio"] = job["reference"]
    dry = job.get("dry", 0)
    for sentence in re.split(r'(?<=[.!?])\s+', text.strip()):
        while sentence:
            n = len(sentence)
            if n > 145:
                n = sentence.rfind(" ", 50, 145)
                if n < 0:
                    n = 145
            part, sentence = sentence[:n], sentence[n:].strip()
            mx.random.seed(7)
            block = next(model.generate(text=part, max_tokens=min(280, 40 + 2*len(part)),
                                        inference_timesteps=10, cfg_value=2., **opts))
            a = np.asarray(block.audio).flatten()
            if not np.isfinite(a).all() or len(a) < block.sample_rate*.12 or np.max(abs(a)) < .003:
                raise ValueError("Invalid samples")
            a = resample_poly(a, 24000, int(block.sample_rate))
            # Gently lower quiet tails after speech. Leave the direct voice intact.
            if dry:
                from scipy.ndimage import maximum_filter1d, uniform_filter1d
                env = maximum_filter1d(np.abs(a), size=1080)
                gain = np.clip(env / (.12 * np.max(env)), 0, 1)
                a *= 1 - dry * (1 - uniform_filter1d(gain, size=600))
            pcm = (a * (26500 / np.max(abs(a)))).astype("<i2").tobytes()
            for start in range(0, len(pcm), 24000):
                yield pcm[start:start+24000]


def main():
    mx.set_cache_limit(256*1024**2)
    model = load_model(str((ROOT/"model").resolve()))
    for line in sys.stdin:
        try:
            job = json.loads(line)
            for pcm in render(model, job):
                emit(pcm=base64.b64encode(pcm).decode("ascii"))
            emit(done=True)
        except Exception as ex:
            emit(error=type(ex).__name__)


if __name__ == "__main__":
    main()
