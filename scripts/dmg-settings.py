# Layout of the disk image: drag the app onto the Applications folder.
files = ["build/DisplayOff.app"]
symlinks = {"Applications": "/Applications"}
icon = "Resources/AppIcon.icns"
format = "UDZO"
background = "builtin-arrow"
window_rect = ((200, 200), (640, 280))
icon_locations = {"DisplayOff.app": (140, 120), "Applications": (500, 120)}
icon_size = 128
