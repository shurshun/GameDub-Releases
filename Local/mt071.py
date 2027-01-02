import sys
import json
from pathlib import Path
from mlx_lm import load, generate
from mlx_lm.sample_utils import make_logits_processors

import mlx.core as mx
mx.set_cache_limit(128 * 1024**2)
model, tokenizer = load(str(Path(__file__).resolve().parents[1]/".local/071/hy"))
def translate(text):
    prompt = tokenizer.apply_chat_template([{"role":"user", "content":
        "Translate the following segment into Russian, without additional explanation.\n\n"+text}],
        tokenize=True, add_generation_prompt=True)
    return generate(model,tokenizer,prompt=prompt,max_tokens=min(100,20+len(text)),
                    logits_processors=make_logits_processors(repetition_penalty=1.06),verbose=False).strip()

if __name__ == '__main__':
    # Compile the decoder on the instruction prefix before the audio clock starts.
    tokens = tokenizer.encode("Translate the following segment into Russian, without additional explanation.")
    generate(model,tokenizer,prompt=tokens,max_tokens=2,verbose=False)
    print("ready",flush=True)
    for line in sys.stdin:
        print(json.dumps(translate(json.loads(line)),ensure_ascii=False),flush=True)
