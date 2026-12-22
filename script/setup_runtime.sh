#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
runtime="$HOME/Library/Application Support/Speechless/Runtime"
python="${PYTHON312:-python3.12}"
"$python" -I -c 'import sys, platform; sys.exit(0 if sys.version_info[:2] == (3,12) and platform.machine()=="arm64" else "Use native arm64 Python 3.12.")'
if [[ ! -f "$runtime/pyvenv.cfg" ]]; then
    "$python" -I -m venv "$runtime"
fi
"$runtime/bin/python3" -I -m pip install --only-binary=:all: --require-virtualenv -r script/requirements.txt
"$runtime/bin/python3" -I -m pip check
"$runtime/bin/python3" -I -c "import cv2, mediapipe, numpy, onnxruntime, sentencepiece, torch, safetensors, einops"
echo "Speechless runtime ready. Run script/convert_flare.py before packaging."
