# Finder layout, in points. See InstallerArt.swift for the paired background.
from pathlib import Path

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

