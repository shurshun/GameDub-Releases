"""Swift owns the API key and HTTPS. Only PCM and translated text cross stdin."""
import json
import os
from pathlib import Path
import queue
import sys
import threading

sys.path.insert(0, str(Path(__file__).resolve().parent))
from live071 import Speech, live


class Hybrid(Speech):
    def open_translator(self):
        self.answers = queue.Queue(1)

    def translate(self, en):
        live.emit(request=en)
        return self.answers.get(timeout=16)


def read_input(engine):
    # Drain input while the recognizer waits for the current translation.
    audio = queue.Queue(24)

    def demux():
        try:
            for line in sys.stdin.buffer:
                if line.startswith(b"T"):
                    engine.answers.put(json.loads(line[1:]), timeout=1)
                elif line == b"E\n":
                    audio.put(None, timeout=1)
                elif line.startswith(b"A"):
                    audio.put(live.base64.b64decode(line[1:].strip(), validate=True), timeout=1)
                else:
                    raise ValueError()
        finally:
            os._exit(0)

    threading.Thread(target=demux,daemon=True).start()
    try:
        while (chunk := audio.get()) is not None:
            engine.feed(chunk)
            live.emit(ack=len(chunk))
        engine.feed(b"",True)
        live.jobs.put(None,timeout=5)
    except Exception:
        live.emit(error="Локальный движок не дождался перевода")
        os._exit(1)


if __name__ == "__main__":
    live.mx.set_cache_limit(256 * 1024**2)
    live.main(Hybrid, read_input)
