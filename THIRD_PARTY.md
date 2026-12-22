# Credits and model terms

## Included material

| Material | Origin | Notice in this tree |
| --- | --- | --- |
| Face tracking, anchors, crops and the PyTorch FLARE port including the decoder dictionary | [Ghostwriter contributors, revision 9762f3b](https://github.com/at-src/ghostwriter-kw/tree/9762f3bbbc4115a8cab107250399f33b22aa16bf) | [MIT](Engine/LICENSE.Ghostwriter) |
| FLARE encoder components in the port | [Jing-Xuan Zhang and contributors](https://github.com/jxzhanggg/FLARE) | [MIT](Engine/flare/LICENSE.FLARE) |
| ConvNeXt portions in the FLARE encoder | [Meta Platforms, Inc. and affiliates](https://github.com/facebookresearch/ConvNeXt) | [MIT](Engine/flare/LICENSE.ConvNeXt) |
| Transformers portions adapted in the FLARE Qwen conformer | [Hugging Face Transformers](https://github.com/huggingface/transformers/tree/v4.42.4) including Qwen, Llama and Mistral | [Apache 2.0](Engine/flare/LICENSE.Transformers) and credits in the file header |

The port is in `Engine/flare/`. Related helpers are `Engine/flanchors.py`, `Engine/flcrops.py` and `Engine/flface.py`. The Qwen conformer header includes upstream attribution. Retain the applicable notices in source and binary distributions.

## Obtained separately

The direct download includes a signed Python environment. See Runtime/Notices and the individual package licences. Speechless downloads the selected model files separately.

| Component | Source and terms |
| --- | --- |
| Auto-AVSR English CTC | [The publisher of this ONNX conversion](https://huggingface.co/eschmechel/auto-avsr-lrs3-vsr-int8-onnx) identifies research and non-commercial restrictions. See [Auto-AVSR](https://github.com/mpc001/auto_avsr) for the original project. |
| Face Landmarker | [Google MediaPipe](https://ai.google.dev/edge/mediapipe/solutions/vision/face_landmarker). Review the model card and terms for the task bundle. |
| Optional FLARE Large | [Ghostwriter conversion](https://huggingface.co/krane5555/ghostwriter-flare/tree/373e73efcc3fc801af34ffcc9f6a1b2f72f83af0) of the [original FLARE checkpoints](https://huggingface.co/Anony94/FLARE-checkpoints), [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/). See [Zhang et al.](https://arxiv.org/abs/2610.19559) for the research. |
| Optional punctuation and capitalisation | [1-800-BAD-CODE English punctuation and truecasing](https://huggingface.co/1-800-BAD-CODE/punctuation_fullstop_truecase_english), Apache 2.0. |
| Experimental decoder, if separately installed | [FLARE-LLM](https://huggingface.co/Anony94/FLARE-checkpoints) and [Qwen2.5-7B](https://huggingface.co/Qwen/Qwen2.5-7B) have separate terms. |

Model terms apply even when files are downloaded directly. Check that your use is covered before downloading. Permission for a commercial use of the code does not by itself authorise commercial use of any model.
