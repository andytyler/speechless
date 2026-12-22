from contextlib import chdir, redirect_stderr
from io import BytesIO, StringIO
import json
from pathlib import Path
import struct
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, call, patch
import weakref

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Engine"))
import live


class LiveTests(unittest.TestCase):
    def setUp(self):
        self.enterContext(chdir(self.enterContext(TemporaryDirectory())))
        self.launch = self.enterContext(patch.object(live, "launch"))
        self.emit = self.enterContext(patch.object(live, "emit"))
        self.mps = self.enterContext(patch.object(live.torch.backends.mps, "is_available", return_value=False))
        self.load = self.enterContext(patch.object(live.flare, "load"))
        self.decode = self.enterContext(patch.object(live, "decode", return_value="hello"))
        self.model = self.load.return_value
        self.model.device = "cpu"
        self.model.encode.return_value = live.torch.ones(1, 25, 768)
        self.reference = [[100, 94], [155, 95], [128, 135], [128, 157]]
        assets = Path.cwd() / "Resources/FLARE"
        self.enterContext(patch.object(live, "MODEL_DIR", assets))
        self.manifest = assets / "manifest.json"
        self.manifest.parent.mkdir(parents=True)
        self.manifest.write_text(json.dumps({"decoder": "small", "preprocess": {"lip_reference": self.reference}}))

    @staticmethod
    def frames(n=25):
        return [(i/25, live.np.full((2, 96, 96), i, live.np.uint8)) for i in range(n)]

    def test_flare_is_the_only_reader_and_loads_before_workers(self):
        engine = live.Engine()
        self.load.assert_called_once_with(self.manifest.parent, device="cpu")
        self.assertEqual(live.Capture(engine, None).ref.tolist(), self.reference)
        self.assertEqual(self.launch.call_args_list, [call(engine.preview_worker), call(engine.final_worker)])
        self.assertEqual(self.decode.call_args.kwargs["beam"], 1)
        self.assertEqual(self.model.encode.call_count, 1)

    def test_missing_or_invalid_alignment_prevents_start(self):
        self.manifest.unlink()
        with self.assertRaises(FileNotFoundError):
            live.Engine()
        for value in ["{", "{}", '{"decoder":"small","preprocess":{"lip_reference":[[1,2]]}}',
                      json.dumps({"decoder": "unsupported", "preprocess": {"lip_reference": self.reference}})]:
            self.manifest.write_text(value)
            with self.assertRaises((ValueError, KeyError)):
                live.Engine()
        self.load.assert_not_called()
        self.launch.assert_not_called()

    def test_unusable_model_never_announces_ready(self):
        self.model.encode.side_effect = RuntimeError("bad encoder")
        with patch.object(live, "FaceTracker"), self.assertRaises(RuntimeError):
            live.main()
        self.emit.assert_not_called()
        self.launch.assert_not_called()

    def test_ready_follows_successful_warmup(self):
        events = []
        self.decode.side_effect = lambda *a, **kw: events.append("decoded")
        self.emit.side_effect = events.append
        with (patch.object(live, "FaceTracker"), patch.object(live, "PunctuationWorker"),
              patch.object(live.sys, "stdin", buffer=BytesIO()), patch.object(live.os, "_exit")):
            live.main()
        self.assertEqual(events, ["decoded", "ready"])

    def test_startup_uses_bundled_assets_and_honours_punctuation_preference(self):
        # Previously installed files in the working directory must be ignored.
        Path("landmarks.task").touch()
        Path("punctuation").mkdir()
        Path("flare-large").mkdir()
        for preference in (None, "0", "1"):
            with (self.subTest(preference=preference), patch.dict(live.os.environ),
                  patch.object(live, "FaceTracker") as tracker,
                  patch.object(live, "PunctuationWorker") as punctuation,
                  patch.object(live.sys, "stdin", buffer=BytesIO()), patch.object(live.os, "_exit")):
                if preference is None:
                    live.os.environ.pop("SPEECHLESS_PUNCTUATION", None)
                else:
                    live.os.environ["SPEECHLESS_PUNCTUATION"] = preference
                live.main()
                tracker.assert_called_once_with(self.manifest.parent / "landmarks.task")
                self.load.assert_called_with(self.manifest.parent, device="cpu")
                punctuation.assert_called_once_with(live.emit, folder=self.manifest.parent, warm=preference != "0")

    def test_unusable_decoder_never_announces_ready(self):
        self.decode.side_effect = RuntimeError("bad incremental decoder")
        self.model.decoder.beam_search.side_effect = RuntimeError("bad decoder")
        with patch.object(live, "FaceTracker"), redirect_stderr(StringIO()), self.assertRaises(RuntimeError):
            live.main()
        self.emit.assert_not_called()
        self.launch.assert_not_called()

    def test_metal_load_error_warms_up_cpu_instead(self):
        self.mps.return_value = True
        self.model.encoder.to.side_effect = [RuntimeError("GPU unavailable"), None]
        with redirect_stderr(StringIO()):
            engine = live.Engine()
        self.assertEqual(engine.model.device, "cpu")
        self.model.encoder.to.assert_has_calls([call("mps"), call("cpu")])
        self.decode.assert_called_once()

    def test_metal_failure_retries_on_cpu_without_reloading(self):
        self.mps.return_value = True
        engine = live.Engine()
        self.assertEqual(engine.model.device, "mps")
        self.model.encode.side_effect = [live.torch.tensor([float("nan")]), live.torch.ones(1)]
        with redirect_stderr(StringIO()):
            enc = engine.encode(live.frames25(self.frames()), lambda:False)
        self.assertEqual(enc.item(), 1)
        self.model.encoder.to.assert_called_with("cpu")
        self.assertEqual(engine.model.device, "cpu")
        self.load.assert_called_once()

    def test_first_caption_needs_no_existing_words(self):
        engine = live.Engine()
        engine.live_id = 3
        engine.previews.get = Mock(side_effect=[(3, self.frames()), StopIteration])
        with self.assertRaises(StopIteration):
            engine.preview_worker()
        self.emit.assert_called_once_with("partial", id=3, text="hello", model="FLARE")
        self.assertEqual(self.decode.call_args.kwargs["beam"], 4)
        self.assertEqual(len(self.model.encode.call_args.args), 2)

    def test_preview_does_not_publish_if_cancelled_during_decode(self):
        engine = live.Engine()
        engine.live_id = 3
        engine.previews.get = Mock(side_effect=[(3, self.frames()), StopIteration])
        def cancel(*args, **kwargs):
            engine.live_id = None
            return "late words"
        self.decode.side_effect = cancel
        with self.assertRaises(StopIteration):
            engine.preview_worker()
        self.emit.assert_not_called()

    def test_finish_wins_over_an_inflight_preview(self):
        for quick in (True, False):
            self.emit.reset_mock()
            engine = live.Engine()
            engine.live_id = 7
            frames = self.frames()
            engine.previews.get = Mock(side_effect=[(7, frames[:-5]), StopIteration])

            def release(enc, cancelled, beam):
                self.assertFalse(cancelled())
                engine.decode = Mock(return_value="complete phrase")
                engine.finish(7, frames, quick_final=quick)
                self.assertTrue(cancelled())
                return "late partial"

            engine.decode = release
            with self.assertRaises(StopIteration):
                engine.preview_worker()
            if not quick:
                job = engine.phrases.get_nowait()
                engine.phrases.get = Mock(side_effect=[job, StopIteration])
                with self.assertRaises(StopIteration):
                    engine.final_worker()
            self.assertEqual(self.emit.call_args_list, [
                call("pending", id=7, text="", model="FLARE"),
                call("final", id=7, text="complete phrase", model="FLARE"),
            ])
            self.assertFalse(engine.pending)
            self.assertEqual(engine.text, "")

    def test_final_includes_tail_and_ignores_cancelled_phrases(self):
        engine = live.Engine()
        frames = self.frames()
        engine.pending.add(2)
        self.decode.reset_mock()
        self.decode.return_value = "every last word"
        engine.phrases.get = Mock(side_effect=[(1, frames, ""), (2, frames, "every"), StopIteration])
        with self.assertRaises(StopIteration):
            engine.final_worker()
        self.decode.assert_called_once()
        self.assertEqual(self.decode.call_args.kwargs["beam"], 10)
        self.assertEqual(self.model.encode.call_args.args[0][-1,0,0], 24)
        self.emit.assert_called_once_with("final", id=2, text="every last word", model="FLARE")
        self.assertFalse(engine.pending)

    def test_quick_finish_updates_tail_before_boundary(self):
        engine = live.Engine()
        engine.text = "old draft"
        self.decode.return_value = "fresh draft"
        engine.finish(9, self.frames(), quick_final=True)
        self.assertTrue(engine.phrases.empty())
        self.assertEqual(self.decode.call_args.kwargs["beam"], 4)
        self.emit.assert_called_with("final", id=9, text="fresh draft", model="FLARE")
        self.assertEqual(engine.text, "")

    def test_weak_or_short_clips_never_reach_decoder(self):
        engine = live.Engine()
        self.decode.reset_mock()
        for quick in (True, False):
            for frames, weak in [(self.frames(), True), (self.frames(6), False)]:
                engine.finish(9, frames, weak=weak, quick_final=quick)
                self.emit.assert_called_with("final", id=9, text="", model="FLARE")
        self.decode.assert_not_called()
        self.assertTrue(engine.phrases.empty())

    def test_motion_and_context_gate_the_first_preview(self):
        for motion_frames in (0, 2, 25):
            engine = live.Engine()
            engine.preview = Mock()
            tracker = Mock()
            tracker.detect.return_value = live.np.zeros((478, 2))
            cap = live.Capture(engine, tracker)
            cap.crop = lambda frame, lm, now: (now, frame)
            cap.motion = lambda lm, now: .08 if now*25 < motion_frames else 0.
            for i in range(19):
                cap.frame(None, i/25)
            engine.preview.assert_not_called()
            for i in range(19, 25):
                cap.frame(None, i/25)
            self.assertEqual(engine.preview.call_count, int(motion_frames == 25))

    def test_stationary_lips_and_tracking_jitter_produce_no_words(self):
        engine = live.Engine()
        self.decode.reset_mock()
        tracker = Mock()
        cap = live.Capture(engine, tracker)
        cap.crop = lambda frame, lm, now: (now, frame)
        face = live.np.zeros((478, 2))
        face[263], face[291], face[14] = (100, 0), (55, 0), (0, 10)
        for i in range(100):
            # Include translation, tracking jitter and a single dropped face.
            lm = face + i * .2
            lm[14, 1] += (i % 3) - 1
            tracker.detect.return_value = None if i == 50 else lm
            cap.frame(None, i/25)
        cap.finish(quick_final=True)
        self.assertTrue(engine.previews.empty())
        self.assertTrue(engine.phrases.empty())
        self.assertTrue(all(c.args[0] == "face" and not c.kwargs["active"] for c in self.emit.call_args_list))
        self.decode.assert_not_called()

    def test_idle_workers_release_the_last_frame_batch_and_caption(self):
        class Frames(list):
            pass

        class Words(str):
            pass

        for preview in (True, False):
            engine = live.Engine()
            engine.live_id = 1
            if not preview:
                engine.pending.add(1)
            refs = []

            def decode(enc, cancelled, beam):
                words = Words("private words")
                refs.append(weakref.ref(words))
                return words

            def get():
                if not refs:
                    batch = Frames(self.frames())
                    refs.append(weakref.ref(batch))
                    return (1, batch) if preview else (1, batch, "")
                # Inspect the worker at its next blocking read, before it returns.
                engine.reset()
                self.emit.reset_mock()
                self.assertEqual(len(refs), 2)
                self.assertIsNone(refs[0]())
                self.assertIsNone(refs[1]())
                raise StopIteration

            engine.decode = decode
            engine.previews.get = engine.phrases.get = get
            with self.assertRaises(StopIteration):
                (engine.preview_worker if preview else engine.final_worker)()

    def test_reset_drops_all_queues(self):
        engine = live.Engine()
        engine.text = "unfinished"
        engine.pending.add(2)
        engine.previews.put((1, []))
        engine.phrases.put((2, [], "draft"))
        engine.reset()
        self.assertEqual(engine.text, "")
        self.assertFalse(engine.pending)
        self.assertTrue(all(q.empty() for q in (engine.previews, engine.phrases)))

    def test_decode_errors_do_not_log_input(self):
        engine = live.Engine()
        engine.pending.add(1)
        engine.phrases.get = Mock(side_effect=[(1, self.frames(), "draft"), StopIteration])
        engine.decode = Mock(side_effect=ValueError("private words"))
        log = StringIO()
        with redirect_stderr(log), self.assertRaises(StopIteration):
            engine.final_worker()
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
