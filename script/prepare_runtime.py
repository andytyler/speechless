#!/usr/bin/env python3
"""Build the ARM64 offline interpreter using pinned artifacts, before app signing.

Example on an Apple silicon build Mac with Xcode tools, Python 3.9+ and zstd:
    python3 script/prepare_runtime.py /path/to/new/Runtime

Only copy the resulting Runtime tree into the app. Sign every Mach-O, including
bin/python3 and torch/bin/torch_shm_manager, before signing the app itself.
Relocation invalidates the wheel vendors' build-time signatures.
"""
import argparse
import email
import hashlib
import platform
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


LOCK = Path(__file__).resolve().with_name("prepare_runtime.lock")
PYTHON = "https://github.com/astral-sh/python-build-standalone/releases/download/20261215/cpython-3.12.16%2B20261215-aarch64-apple-darwin-install_only_stripped.tar.gz"
LICENSES = "https://github.com/astral-sh/python-build-standalone/releases/download/20261215/cpython-3.12.16%2B20261215-aarch64-apple-darwin-pgo%2Blto-full.tar.zst"
OPENCV = "https://files.pythonhosted.org/packages/4a/e7/b70a2d9ab205110d715906fc8ec83fbb00404aeb3a37a0654fdb68eb0c8c/opencv-python-4.10.0.84.tar.gz"
TOOLS = """cmake==3.31.6 --hash=sha256:da9d4fd9abd571fd016ddb27da0428b10277010b23bb21e3678f8b9e96e1686e
ninja==1.11.1.3 --hash=sha256:2b4879ea3f1169f3d855182c57dcc84d1b5048628c8b7be0d702b81882a37237
"""


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def fetch(url, target, expected, offline):
    def verify(f):
        if hashlib.sha256(f.read_bytes()).hexdigest() != expected:
            raise RuntimeError(f"Checksum mismatch for {f.name}")

    if not target.exists():
        if offline:
            raise FileNotFoundError(target)
        target.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=target.parent) as f:
            run("/usr/bin/curl", "-fSL", "--proto", "=https", "--retry", "3",
                "--max-time", "480", url, "-o", f.name)
            verify(Path(f.name))
            shutil.copyfile(f.name, target)
    verify(target)


def dependencies(build, cache, offline):
    python = cache / "python.tar.gz"
    notices = cache / "pbs-full.tar.zst"
    opencv = cache / "cvbuild/opencv.tar.gz"
    fetch(PYTHON, python, "608715a9847420a9928bdf8d2fb8138b85fdd688880a5f957c25513160597255", offline)
    fetch(LICENSES, notices, "048c169011966390a1532ff083434b22a8e2fbbf8d70d8a315f4ed1b65152ba2", offline)
    fetch(OPENCV, opencv, "72d234e4582e9658ffea8e9cae5b63d488ad06994ef12d81dc303b17472f3526", offline)

    run("/usr/bin/tar", "-xzf", python, "-C", build)
    (build / "cvbuild").mkdir()
    run("/usr/bin/tar", "-xzf", opencv, "-C", build / "cvbuild")
    (build / "licenses").mkdir()
    with subprocess.Popen(["zstd", "-dc", notices], stdout=subprocess.PIPE) as archive:
        run("/usr/bin/tar", "-xf", "-", "-C", build / "licenses",
            "python/licenses", "python/PYTHON.json", stdin=archive.stdout)
        if archive.wait() != 0:
            raise RuntimeError("Could not extract CPython license records")

    tools = build / "tools.txt"
    tools.write_text(TOOLS)
    for source, destination, wheel_dir in [
        (LOCK, build / "package-staging", cache / "wheels"),
        (tools, build / "cvbuild/tools", cache / "cvbuild/buildwheels"),
    ]:
        pip = [build / "python/bin/python3", "-I", "-B", "-m", "pip", "--isolated",
               "--disable-pip-version-check"]
        # The lock includes transitive packages. OpenCV is built from source below.
        args = ["--require-hashes", "--only-binary=:all:", "--no-deps", "-r", source]
        if not offline:
            wheel_dir.mkdir(parents=True, exist_ok=True)
            run(*pip, "download", "--index-url", "https://pypi.org/simple", "-d", wheel_dir, *args)
        run(*pip, "install", "--no-index", "--ignore-installed", "--no-compile",
            "--find-links", wheel_dir, "--target", destination, *args)


def build_opencv(build, jobs):
    """Use image and calibration routines without bundling unused video codecs."""
    tools = build / "cvbuild/tools"
    src = build / "cvbuild/opencv-python-4.10.0.84/opencv"
    out = build / "cvbuild/out"
    py = build / "python"
    wheels = build / "package-staging"
    env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", PYTHONNOUSERSITE="1",
               PYTHONDONTWRITEBYTECODE="1", PYTHONPATH=str(wheels), HOME=str(build))
    options = """
        BUILD_LIST=core,imgproc,imgcodecs,calib3d,python3 BUILD_opencv_python3=ON
        OPENCV_SKIP_PYTHON_LOADER=ON OPENCV_GENERATE_SETUPVARS=OFF OPENCV_ENABLE_NONFREE=OFF
        OPENCV_SKIP_DOWNLOAD_ALL=ON BUILD_SHARED_LIBS=OFF BUILD_TESTS=OFF BUILD_PERF_TESTS=OFF
        BUILD_EXAMPLES=OFF BUILD_opencv_apps=OFF BUILD_JPEG=ON WITH_JPEG=ON BUILD_ZLIB=ON
        BUILD_IPP_IW=OFF WITH_IPP=OFF WITH_CAROTENE=OFF WITH_KLEIDICV=OFF WITH_PNG=OFF
        WITH_OPENEXR=OFF WITH_TIFF=OFF WITH_WEBP=OFF WITH_OPENJPEG=OFF WITH_JASPER=OFF WITH_AVIF=OFF
        WITH_OPENCL=OFF WITH_GSTREAMER=OFF WITH_FFMPEG=OFF WITH_EIGEN=OFF WITH_PROTOBUF=OFF
        WITH_LAPACK=OFF WITH_TBB=OFF WITH_ITT=OFF WITH_ADE=OFF WITH_AVFOUNDATION=OFF
        WITH_CAP_IOS=OFF WITH_QUIRC=OFF WITH_OBSENSOR=OFF WITH_IMGCODEC_HDR=OFF
        WITH_IMGCODEC_SUNRASTER=OFF WITH_IMGCODEC_PXM=OFF WITH_IMGCODEC_PFM=OFF WITH_OPENVX=OFF
        WITH_OPENNI=OFF WITH_OPENNI2=OFF WITH_INF_ENGINE=OFF ENABLE_PRECOMPILED_HEADERS=OFF
        CPU_DISPATCH= CMAKE_BUILD_TYPE=Release CMAKE_OSX_ARCHITECTURES=arm64
        CMAKE_OSX_DEPLOYMENT_TARGET=14.0
    """
    run(tools / "cmake/data/bin/cmake", "-G", "Ninja", "-S", src, "-B", out,
        f"-DCMAKE_MAKE_PROGRAM={tools}/bin/ninja",
        f"-DOPENCV_DOWNLOAD_PATH={build}/cvbuild/cache",
        f"-DPYTHON3_EXECUTABLE={py}/bin/python3",
        f"-DPYTHON3_INCLUDE_DIR={py}/include/python3.12",
        f"-DPYTHON3_LIBRARY={py}/lib/libpython3.12.dylib",
        f"-DPYTHON3_NUMPY_INCLUDE_DIRS={wheels}/numpy/core/include",
        f"-DCMAKE_C_FLAGS=-ffile-prefix-map={build}=/src",
        f"-DCMAKE_CXX_FLAGS=-ffile-prefix-map={build}=/src",
        *["-D" + option for option in options.split()], env=env)
    # Remove build-machine paths from compiled-in diagnostic strings.
    for path in [out / "modules/core/version_string.inc", out / "opencv_data_config.hpp"]:
        path.write_text(path.read_text().replace(str(build), "/src"))
    run(tools / "bin/ninja", "-C", out, f"-j{jobs}", "opencv_python3", env=env)


def excluded(rel):
    parts = rel.parts
    if set(parts) & {"__pycache__", "tests", "test"} or rel.suffix in {
        ".pyc", ".pyi", ".pth", ".a", ".dll", ".exe",
        ".tflite", ".onnx", ".safetensors", ".task", ".model"
    }:
        return True
    if rel.name in (".DS_Store", "direct_url.json", "RECORD", "INSTALLER", "REQUESTED"):
        return True
    return False


def copy_tree(src, dst, ignore):
    def skips(path, names):
        return [n for n in names if ignore((Path(path) / n).relative_to(src))]

    shutil.copytree(src, dst, ignore=skips, copy_function=shutil.copyfile)


def defer_plotting(packages):
    """Avoid building a font cache when the face tracker starts."""
    drawing = packages / "mediapipe/tasks/python/vision/drawing_utils.py"
    text = drawing.read_text()
    statement = "import matplotlib.pyplot as plt"
    if "# Speechless: defer" in text:
        return
    if text.count(statement) != 1 or text.count("  plt.figure(") != 1:
        raise RuntimeError("Check MediaPipe drawing imports before packaging")
    drawing.write_text(text.replace(statement, "# Speechless: defer plotting imports until plot_landmarks is called.")
                           .replace("  plt.figure(", "  " + statement + "\n  plt.figure("))


def assemble(build, output):
    pyroot = build / "python"
    libs = output / "lib/python3.12"
    (output / "bin").mkdir(parents=True)
    shutil.copyfile(pyroot / "bin/python3.12", output / "bin/python3")
    copy_tree(pyroot / "lib/python3.12", libs, lambda p: excluded(p) or p.parts[0] in {
        "site-packages", "ensurepip", "venv", "idlelib", "turtledemo", "tkinter"
    } or p.name.startswith(("_tkinter.", "_xxtestfuzz.", "config-3.12")))
    # Pin CPython's getpath prefix search inside the signed bundle so a
    # parent-directory lib/python312.zip (e.g. /Applications/lib/python312.zip)
    # cannot hijack stdlib or sitecustomize.
    (output / "lib/python312.zip").write_bytes(b"PK\x05\x06" + bytes(18))
    packages = libs / "site-packages"
    copy_tree(build / "package-staging", packages, lambda p: excluded(p)
              or p.parts[0] in {"bin", "cv2"} or p.parts[0].startswith("opencv_contrib_python-")
              or str(p) in {"torch/include", "torch/share", "torch/bin/protoc",
                            "torch/bin/protoc-3.13.0.0", "onnxruntime/datasets"}
              or p.suffix in {".c", ".cpp", ".h", ".hpp"})
    cv2 = build / "cvbuild/out/lib/python3/cv2.cpython-312-darwin.so"
    shutil.copyfile(cv2, packages / cv2.name)
    defer_plotting(packages)
    copy_notices(build, output, packages)
    audit(output)


def copy_notices(build, output, packages):
    notices = output / "Notices"
    copy_tree(build / "licenses/python/licenses", notices / "CPython", lambda p: False)
    cv = build / "cvbuild/opencv-python-4.10.0.84/opencv"
    licenses = {
        "OpenCV.txt": "LICENSE",
        "JPEG-turbo.txt": "3rdparty/libjpeg-turbo/LICENSE.md",
        "IJG.txt": "3rdparty/libjpeg-turbo/README.ijg",
        "zlib.txt": "3rdparty/zlib/LICENSE",
    }
    for name, path in licenses.items():
        shutil.copyfile(cv / path, notices / name)

    # Some wheels declare the Apache Software License but omit its text.
    for name in ("flatbuffers", "safetensors", "sentencepiece"):
        dist = next(packages.glob(name + "-*.dist-info"))
        shutil.copyfile(cv / "LICENSE", dist / "LICENSE.txt")
    lines = ["Speechless runtime dependencies", "",
             "CPython 3.12.16, python-build-standalone build 20261215 (Apple silicon)",
             "OpenCV 4.10.0, image-only build with libjpeg-turbo 3.0.3 and zlib 1.3.1",
             "This software is based in part on the work of the Independent JPEG Group.",
             "These notices are stored in Runtime/Notices.", "",
             "Additional packages and license files relative to Runtime/lib/python3.12/site-packages", ""]
    for dist in sorted(packages.glob("*.dist-info")):
        metadata = email.message_from_bytes((dist / "METADATA").read_bytes())
        lines.append(f"{metadata['Name']} {metadata['Version']}")
        files = [p for p in dist.rglob("*") if p.is_file() and (
            "licenses" in p.parts or p.name.upper().startswith(("LICENSE", "COPYING", "NOTICE")))]
        if metadata["Name"] == "onnxruntime":
            files += [packages / "onnxruntime/LICENSE", packages / "onnxruntime/ThirdPartyNotices.txt"]
        if not files:
            raise RuntimeError(f"Missing license record for {dist.name}")
        lines.extend(f"  {p.relative_to(packages)}" for p in sorted(files))
    (notices / "Dependencies.txt").write_text("\n".join(lines) + "\n")


def audit(output):
    binaries = []
    for path in output.rglob("*"):
        if path.is_symlink():
            raise RuntimeError(f"Unexpected runtime symlink {path}")
        if not path.is_file():
            continue
        with path.open("rb") as f:
            header = f.read(4)
        if header not in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"):
            continue
        path.chmod(0o755)
        binaries.append(str(path))
    if str(output / "bin/python3") not in binaries:
        raise RuntimeError("No Mach-O interpreter found")
    # Wheel build machines sometimes leave unrelated search paths behind.
    info = subprocess.check_output(["/usr/bin/otool", "-arch", "arm64", "-l", *binaries], text=True)
    current = None
    for line in info.splitlines():
        if line.endswith(":") and line[:-1] in binaries:
            current = line[:-1]
        elif line.strip().startswith("path /"):
            rpath = line.strip()[5:].split(" (offset ")[0]
            if current is None:
                raise RuntimeError("Could not identify binary for rpath")
            run("/usr/bin/install_name_tool", "-delete_rpath", rpath, current)
        elif line.strip().startswith("name /") and not line.strip().startswith(
            ("name /System/Library/", "name /usr/lib/", "name /DLC/")):
            raise RuntimeError(f"Unexpected absolute dependency in {current}: {line}")
    print(f"Assembled {len(binaries)} native components", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("destination", type=Path, help="New runtime directory outside any signed bundle")
    parser.add_argument("--cache", type=Path, default=Path.home() / "Library/Caches/SpeechlessBuild/3.12.16")
    parser.add_argument("--offline", action="store_true", help="Use already downloaded and verified artifacts")
    parser.add_argument("--jobs", type=int, default=8)
    args = parser.parse_args()
    dest = args.destination.expanduser().resolve()
    if platform.machine() != "arm64" or sys.platform != "darwin":
        parser.error("This runtime is built on an Apple silicon Mac.")
    if not shutil.which("zstd"):
        parser.error("Install zstd on the build Mac to unpack the CPython notices.")
    if args.jobs < 1 or dest.exists():
        parser.error("Use a positive --jobs value and a new destination.")
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="speechless-runtime-") as tmp:
        build = Path(tmp).resolve()
        dependencies(build, args.cache.expanduser().resolve(), args.offline)
        build_opencv(build, args.jobs)
        assemble(build, build / "Runtime")
        shutil.move(str(build / "Runtime"), str(dest))
    print("Runtime ready for signing at", dest)


if __name__ == "__main__":
    main()

