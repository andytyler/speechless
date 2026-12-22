"""Check the signed app's camera access, independently of the signing inputs."""
import plistlib
from pathlib import Path
import subprocess
import sys


def check_app(bundle):
    info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    if not info.get("NSCameraUsageDescription", "").strip():
        raise SystemExit("Missing camera usage description")
    if "NSMicrophoneUsageDescription" in info:
        raise SystemExit("Speechless must not request microphone access")

    signature = subprocess.check_output(
        ["codesign", "--display", "--xml", "--entitlements", "-", str(bundle)]
    )
    rights = plistlib.loads(signature) if signature else {}
    if rights.get("com.apple.security.device.camera") is not True:
        raise SystemExit("Missing camera entitlement in the signed Speechless app")
    if rights.get("com.apple.security.device.audio-input") or rights.get("com.apple.security.device.microphone"):
        raise SystemExit("Unexpected microphone entitlement in the signed Speechless app")


if __name__ == "__main__":
    check_app(Path(sys.argv[1]))
