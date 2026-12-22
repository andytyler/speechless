# Finder layout, in points. See InstallerArt.swift for the paired background.
from pathlib import Path
import subprocess

bundle = Path(defines["app"])
files = [str(bundle)]
symlinks = {"Applications": "/Applications"}
# Let Finder decide how to display .app. SetFile adds FinderInfo to the
# signed bundle and causes strict signature verification to reject it.
hide_extensions = []
icon = str(bundle / "Contents/Resources/Speechless.icns")
background = str(Path(defines["art"]) / "Install.png")
window_rect = ((215, 155), (680, 414))
icon_locations = {bundle.name: (184, 213), "Applications": (496, 213)}
text_size = 14
icon_size = 120
show_toolbar = False
show_status_bar = False
show_sidebar = False
include_icon_view_settings = True
include_list_view_settings = False
format = "ULFO"
filesystem = "HFS+"

def create_hook(mount_point, options):
    """Check the copied app while the newly created disk image is writable."""
    copied = Path(mount_point) / bundle.name
    if not copied.is_dir() or copied.is_symlink() or copied.samefile(bundle):
        raise RuntimeError("Expected an independent copy of the signed app")
    # HFS+ can acquire FinderInfo on hidden dependencies during the copy.
    # Limit cleanup to that metadata on the new copy, then check all signatures.
    subprocess.run(["/usr/bin/xattr", "-rds", "com.apple.FinderInfo", copied], check=True)
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", copied], check=True)

