from contextlib import chdir, redirect_stderr
from io import BytesIO, StringIO
import json
import os
from pathlib import Path
import struct
import sys
from tempfile import TemporaryDirectory
from threading import Event
import unittest
from unittest.mock import Mock, patch
import weakref

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Engine"))
import live


class LiveTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(chdir(self.enterContext(TemporaryDirectory())))
        self.enterContext(patch.dict(os.environ, {"SPEECHLESS_FLARE": "1"}))
        self.enterContext(patch.object(live.ort, "InferenceSession"))
        self.launch = self.enterContext(patch.object(live, "launch"))
        self.emit = self.enterContext(patch.object(live, "emit"))
        Path("tokens.json").write_text('["", "hello", ""]')

    def install_manifest(self):
        folder = Path("flare-large")
        folder.mkdir()
        for name in ("encoder.safetensors", "decoder.safetensors"):
            (folder / name).touch()
        reference = [[100, 94], [155, 95], [128, 135], [128, 157]]
        (folder / "manifest.json").write_text(json.dumps({"preprocess": {"lip_reference": reference}}))
        return reference

    def test_flare_default_and_explicit_opt_out(self):
        reference = self.install_manifest()
        del os.environ["SPEECHLESS_FLARE"]
        engine = live.Engine()
        self.assertTrue(engine.use_flare)
        self.assertEqual(live.Capture(engine, None).ref.tolist(), reference)
        self.launch.assert_any_call(engine.deep_worker)
        self.launch.reset_mock()
        os.environ["SPEECHLESS_FLARE"] = "0"
        with patch.object(Path, "is_file", side_effect=AssertionError("FLARE files accessed")):
            engine = live.Engine()
        self.assertFalse(engine.use_flare)
        self.assertEqual(self.launch.call_count, 2)
        engine.set_deep(True)
        self.emit.assert_called_once_with("llm", text="off")
        self.assertFalse(engine.deep_wanted)

    def test_missing_or_invalid_alignment_keeps_base_reader(self):
        self.assertIsNone(live.flare_reference())
        self.install_manifest()
        for manifest in ["{", "{}", '{"preprocess":{"lip_reference":[[1,2]]}}']:
            Path("flare-large/manifest.json").write_text(manifest)
            self.assertIsNone(live.flare_reference())
        engine = live.Engine()
        self.assertEqual(live.Capture(engine, None).ref.shape, (4, 2))
        engine.ctc_final_worker = Mock()
        engine.final_worker()
        engine.ctc_final_worker.assert_called_once()
        self.assertTrue(engine.visual_loaded.is_set())

    def test_base_final_includes_tail_and_ignores_cancelled_phrases(self):
        engine = live.Engine()
        frames = list(range(20))
        engine.pending.add(2)
        engine.quick = Mock(return_value="every last word")
        engine.phrases.get = Mock(side_effect=[(1, frames, ""), (2, frames, "every"), StopIteration])
        with self.assertRaises(StopIteration):
            engine.ctc_final_worker()
        engine.quick.assert_called_once_with(frames)
        self.emit.assert_called_once_with("final", id=2, text="every last word", model="Auto-AVSR")
        self.assertFalse(engine.pending)

    def test_already_flushed_draft_avoids_duplicate_decoding(self):
        engine = live.Engine()
        engine.text = "fresh draft"
        engine.finish(9, [], quick_final=True)
        self.assertTrue(engine.phrases.empty())
        self.emit.assert_called_with("final", id=9, text="fresh draft", model="Auto-AVSR")
        self.assertEqual(engine.text, "")

    def test_idle_workers_release_the_last_frame_batch_and_caption(self):
        class Frames(list):
            pass

        class Words(str):
            pass

        for preview in (True, False):
            engine = live.Engine()
            engine.live_id = 1
            engine.pending.add(1)
            refs = []

            def quick(frames):
                words = Words("private words")
                refs.append(weakref.ref(words))
                return words

            def get():
                if not refs:
                    batch = Frames(range(10))
                    refs.append(weakref.ref(batch))
                    return (1, batch) if preview else (1, batch, "")
                # Inspect the worker at its next blocking read, before it returns.
                engine.reset()
                self.emit.reset_mock()
                self.assertEqual(len(refs), 2)
                self.assertIsNone(refs[0]())
                self.assertIsNone(refs[1]())
                raise StopIteration

            engine.quick = quick
            engine.previews.get = engine.phrases.get = get
            with self.assertRaises(StopIteration):
                (engine.preview_worker if preview else engine.ctc_final_worker)()

    def test_reset_drops_all_queues_and_releases_waiting_refinement(self):
        engine = live.Engine()
        engine.text = "unfinished"
        engine.pending.add(2)
        engine.previews.put((1, []))
        engine.phrases.put((2, [], "draft"))
        finished = Event()
        engine.deep_busy = True
        engine.deep.put((2, object(), finished))
        engine.reset()
        self.assertEqual(engine.text, "")
        self.assertFalse(engine.pending)
        self.assertTrue(all(q.empty() for q in (engine.previews, engine.phrases, engine.deep)))
        self.assertTrue(finished.is_set())
        self.assertFalse(engine.deep_busy)

    def test_decode_errors_do_not_log_input(self):
        engine = live.Engine()
        engine.pending.add(1)
        engine.phrases.get = Mock(side_effect=[(1, list(range(8)), "draft"), StopIteration])
        engine.quick = Mock(side_effect=ValueError("private words"))
        log = StringIO()
        with redirect_stderr(log), self.assertRaises(StopIteration):
            engine.ctc_final_worker()
        self.assertIn("ValueError", log.getvalue())
        self.assertNotIn("private words", log.getvalue())
        self.assertNotIn("draft", log.getvalue())

    def test_format_length_is_utf8_bytes_and_preserves_next_message(self):
        worker = Mock()
        payload = json.dumps({"id": 33, "text": "I’m here"}, ensure_ascii=False).encode()
        stream = BytesIO(struct.pack(">I", len(payload)) + payload + struct.pack(">I", 7))
        self.assertTrue(live.read_format_request(stream, worker))
        worker.request.assert_called_once_with(33, "I’m here")
        self.assertEqual(stream.read(), struct.pack(">I", 7))

    def test_malformed_format_does_not_enqueue_work(self):
        worker = Mock()
        for payload in [b"{", b"\xff", b'{"id":true,"text":"x"}', b'{"id":7,"text":[]}', b"[]"]:
            stream = BytesIO(struct.pack(">I", len(payload)) + payload)
            self.assertTrue(live.read_format_request(stream, worker))
        for raw in [b"", struct.pack(">I", 3) + b"{}", struct.pack(">I", 1_048_577)]:
            self.assertFalse(live.read_format_request(BytesIO(raw), worker))
        worker.request.assert_not_called()
