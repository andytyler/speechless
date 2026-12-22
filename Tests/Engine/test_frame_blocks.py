from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "Engine"))
try:
    import torch
except ModuleNotFoundError:
    torch = None


@unittest.skipIf(torch is None, "FLARE requires PyTorch")
class FrameBlockTests(unittest.TestCase):
    def setUp(self):
        from flare.convnext import ConvEncoderT

        class TinyEncoder(ConvEncoderT):
            def __init__(self):
                torch.nn.Module.__init__(self)
                # Asymmetric weights expose reversed, missing or shifted neighbours.
                self.frontend3D = torch.nn.Conv3d(1, 1, (5, 1, 1), padding=(2, 0, 0), bias=False)
                with torch.no_grad():
                    self.frontend3D.weight.copy_(torch.tensor([1., 2., 4., 8., 16.]).view(1, 1, 5, 1, 1))
                self.trunk = torch.nn.Flatten()

        self.encoder = TinyEncoder().eval()

    def test_windows_match_full_sequence_at_ends_and_internal_seams(self):
        with torch.inference_mode():
            for frames in (1, 2, 5, 63, 64, 65, 66, 127, 128, 129, 247, 490):
                with self.subTest(frames=frames):
                    data = torch.arange(1, 4 * frames + 1, dtype=torch.float32).reshape(2, 1, frames, 1, 2)
                    expected = self.encoder._forward_full(data)
                    with patch.object(self.encoder, "_forward_full", wraps=self.encoder._forward_full) as run:
                        actual = self.encoder._forward_blocks(data)
                    self.assertEqual(run.call_count, (frames + 63) // 64)
                    for call in run.call_args_list:
                        self.assertEqual(call.args[0].shape, (2, 1, 68, 1, 2))
                    self.assertTrue(actual.is_contiguous())
                    torch.testing.assert_close(actual, expected, rtol=0, atol=0)

    def test_only_mps_inference_uses_blocks(self):
        sample = Mock()
        sample.device.type = "mps"
        with patch.object(self.encoder, "_forward_full") as full, patch.object(self.encoder, "_forward_blocks") as blocks:
            self.assertIs(self.encoder(sample), full.return_value)
            with torch.inference_mode():
                self.assertIs(self.encoder(sample), blocks.return_value)
                self.encoder.train()
                self.assertIs(self.encoder(sample), full.return_value)
                self.encoder.eval()
                sample.device.type = "cpu"
                self.assertIs(self.encoder(sample), full.return_value)
            blocks.assert_called_once_with(sample)
