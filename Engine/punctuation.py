"""Local truecasing and punctuation for live captions and finished dictation."""
from pathlib import Path
from queue import SimpleQueue
import re
from threading import Thread


_WORD = re.compile(r"[a-zA-Z0-9]+(?:['’][a-zA-Z0-9]+)*")
_MARKS = ("", "", ".", ",", "?")  # Avoid inserting full stops inside acronyms.


def safe_result(source, candidate):
    """Only case and a single sentence mark after a word may change."""
    words, proposed = source.split(" "), candidate.split(" ")
    if len(words) != len(proposed):
        return source
    result = []
    for original, token in zip(words, proposed):
        suffix = token[-1:] if token.endswith((".", ",", "?")) else ""
        word = token.removesuffix(suffix)
        if (not _WORD.fullmatch(original) or not word.isascii()
                or word.lower() != original.replace("’", "'").lower()):
            return source
        # Preserve names, identifiers, numbers and the original apostrophe style.
        if original.islower() and not any(c.isdigit() for c in original):
            original = "".join(c.upper() if predicted.isupper() else c
                               for c, predicted in zip(original, word))
        result.append(original + suffix)
    return " ".join(result)


class Punctuator:
    """1-800-BAD-CODE/punctuation_fullstop_truecase_english, CPU only."""

    def __init__(self, folder):
        import onnxruntime as ort
        import sentencepiece as sp

        options = ort.SessionOptions()
        options.intra_op_num_threads = 2
        options.inter_op_num_threads = 1
        options.add_session_config_entry("session.intra_op.allow_spinning", "0")
        self.tokenizer = sp.SentencePieceProcessor(model_file=str(folder / "english.model"))
        self.model = ort.InferenceSession(str(folder / "english.onnx"), options,
                                          providers=["CPUExecutionProvider"])

    def format(self, text):
        import numpy as np

        if len(text) > 4096 or not all(_WORD.fullmatch(word) for word in text.split(" ")):
            return text
        ids = self.tokenizer.encode(text.replace("’", "'").lower(), add_bos=True, add_eos=True)
        if len(ids) > 256:  # Training limit. Never truncate a long dictation.
            return text
        _, marks, caps, _ = self.model.run(None, {"input_ids": np.asarray([ids], dtype=np.int64)})
        output = []
        for i, token in enumerate(ids[1:-1], start=1):
            piece = self.tokenizer.id_to_piece(token)
            chars = "".join(c.upper() if j < 16 and caps[0, i, j] else c
                            for j, c in enumerate(piece))
            output.append(chars + _MARKS[marks[0, i]])
        return safe_result(text, "".join(output).replace("▁", " ").strip())


class PunctuationWorker:
    """Load, format and unload on a single background thread in request order."""

    _WARM = object()
    _UNLOAD = object()

    def __init__(self, emit, warm=False, folder=Path("punctuation")):
        self.emit = emit
        self.folder = folder
        self.jobs = SimpleQueue()
        self.thread = Thread(target=self._run, name="punctuation", daemon=True)
        self.thread.start()
        if warm:
            self.warm()

    def warm(self):
        self.jobs.put(self._WARM)

    def request(self, key, text):
        self.jobs.put((key, text))

    def unload(self):
        self.jobs.put(self._UNLOAD)

    def close(self):
        self.jobs.put(None)
        self.thread.join(timeout=2)

    def _run(self):
        model = None
        while True:
            job = self.jobs.get()
            if job is None:
                return
            if job is self._UNLOAD:
                model = None
                continue
            try:
                if model is None and all((self.folder / name).is_file()
                                         for name in ("english.model", "english.onnx")):
                    model = Punctuator(self.folder)
                if job is self._WARM:
                    if model is not None:
                        model.format("hello")
                    continue
                result = model.format(job[1]) if model is not None else job[1]
            except Exception:
                # Formatting is optional. Do not log a user's text on failures.
                if job is self._WARM:
                    continue
                result = job[1]
            self.emit("formatted", id=job[0], text=result)
            del job, result
