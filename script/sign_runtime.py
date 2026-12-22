#!/usr/bin/env python3
"""Sign all ARM Mach-O runtime files, including the interpreter and extensionless helpers."""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import hashlib
import os
import subprocess
import sys
import time

MAGIC = {bytes.fromhex(h) for h in ("cffaedfe", "feedfacf", "cefaedfe", "feedface",
                                    "cafebabe", "bebafeca", "cafebabf", "bfbafeca")}

def sign_runtime(root, identity):
    if not root.joinpath("bin/python3").is_file():
        raise SystemExit("Missing Python runtime")
    targets = []
    for f in sorted(root.rglob("*")):
        if f.is_symlink():
            raise SystemExit(f"Unexpected symlink {f}")
        if not f.is_file():
            continue
        if f.suffix.lower() in {".onnx",".task",".safetensors",".model",".pth.tar",".tflite",".ckpt",".pt",".p12",".p8"}:
            raise SystemExit(f"Model or private file in runtime {f}")
        with f.open("rb") as src:
            native = src.read(4) in MAGIC
        if not native:
            if f.suffix in {".dylib",".so"}:
                raise SystemExit(f"Unrecognised native library {f}")
            continue
        targets.append(f)
    if root / "bin/python3" not in targets or len(targets) < 10:
        raise SystemExit("Incomplete runtime")
    print(f"Signing {len(targets)} native runtime components",flush=True)
    def sign(item):
        i,f=item
        path = f.relative_to(root).as_posix()
        identifier = 'dev.ajt.speechless.runtime.' + hashlib.sha256(path.encode()).hexdigest()[:20]
        cmd = ["/usr/bin/codesign","--force","--options","runtime","--timestamp",
               "--identifier",identifier,"--sign",identity,str(f)]
        for attempt in range(0 if "--verify" in sys.argv else 3):
            result = subprocess.run(cmd, capture_output=True, text=True)
            if result.returncode==0: break
            if attempt==2: raise RuntimeError(f"Failed to sign {path}: {result.stderr}")
            time.sleep(3+attempt*3)
        subprocess.run(["/usr/bin/codesign","--verify","--strict",str(f)],check=True)
        check = subprocess.run(["/usr/bin/codesign","-dvv",str(f)],check=True,capture_output=True,text=True).stderr
        if not all(m in check for m in ("Authority=Developer ID Application:", "Timestamp=", "(runtime)")):
            raise RuntimeError("Incomplete developer signature "+path)
        team = next((line[15:] for line in check.splitlines() if line.startswith("TeamIdentifier=")), "")
        if not team or team == "not set":
            raise RuntimeError("Missing signing team "+path)
        if i % 20==0: print("Verified through",i,flush=True)
        return team
    with ThreadPoolExecutor(max_workers=5) as pool:
        teams = set(pool.map(sign,enumerate(targets,1)))
    if len(teams) != 1:
        raise RuntimeError("Native components must use the same signing team")
    print("Verified all native signatures and secure timestamps", flush=True)

if __name__ == "__main__":
    sign_runtime(Path(sys.argv[1]),sys.argv[2])

