# Credits and model terms

## Included material

| Material | Origin | Notice in this tree |
| --- | --- | --- |
| Face tracking, anchors, crops and the PyTorch FLARE port including the decoder dictionary | [Ghostwriter contributors, revision 9762f3b](https://github.com/at-src/ghostwriter-kw/tree/9762f3bbbc4115a8cab107250399f33b22aa16bf) | [MIT](Engine/LICENSE.Ghostwriter) |
| FLARE encoder components in the port | [Jing-Xuan Zhang and contributors](https://github.com/jxzhanggg/FLARE) | [MIT](Engine/flare/LICENSE.FLARE) |
| ConvNeXt portions in the FLARE encoder | [Meta Platforms, Inc. and affiliates](https://github.com/facebookresearch/ConvNeXt) | [MIT](Engine/flare/LICENSE.ConvNeXt) |
| Transformers portions adapted in the FLARE visual encoder | [Hugging Face Transformers](https://github.com/huggingface/transformers/tree/v4.42.4) including Qwen, Llama and Mistral | [Apache 2.0](Engine/flare/LICENSE.Transformers) and credits in the file header |

The port is in `Engine/flare/`. Related helpers are `Engine/flanchors.py`, `Engine/flcrops.py` and `Engine/flface.py`. The conformer header includes upstream attribution. Retain the applicable notices in source and binary distributions.

## Bundled reader

Speechless converts the [FLARE Large fine-tuned checkpoint](https://huggingface.co/Anony94/FLARE-checkpoints/tree/4274a85d71186eda7ac425e13e0de27596b3265a) from the revision marked MIT by its publisher. See [Zhang et al.](https://arxiv.org/abs/2610.19559) and the [MIT notice](Engine/flare/LICENSE.FLARE). The packaged FLARE directory contains the notice and a manifest with the original URL and SHA-256. The build script extracts the encoder and small decoder directly, converts them to FP16 and verifies them against [the pinned digests](script/flare.sha256).

## Other bundled components

The direct download includes a signed Python environment. See Runtime/Notices and the individual package licences. In the bundled MediaPipe drawing utility, Speechless defers the plotting import until a plot is requested to avoid generating a font cache at startup.

| Component | Source and terms |
| --- | --- |
| Face tracking | [Google MediaPipe Face Landmarker](https://ai.google.dev/edge/mediapipe/solutions/vision/face_landmarker), [face mesh model card](https://storage.googleapis.com/mediapipe-assets/Model%20Card%20MediaPipe%20Face%20Mesh%20V2.pdf) and [task bundle](https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task) |
| English punctuation and capitalisation | [1-800-BAD-CODE English punctuation and truecasing](https://huggingface.co/1-800-BAD-CODE/punctuation_fullstop_truecase_english/tree/b26fd1c40e88678859048898218ea4edcc24c84a), Apache 2.0 |

The [Apache 2.0 text](Engine/flare/LICENSE.Transformers) is included with the app. The task bundle, tokenizer and punctuation weights are supplied unchanged. Their versioned sources and SHA-256 digests are in the conversion script and digest list.
