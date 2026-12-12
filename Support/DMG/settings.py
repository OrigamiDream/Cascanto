# Finder reads these settings from the image even on a headless build host.
app = "dist/Cascanto.app"
files = [app]
symlinks = {"Applications": "/Applications"}
icon = app + "/Contents/Resources/Cascanto.icns"
background = ".build/DMG/Background.png"
window_rect = ((200, 150), (640, 420))
icon_locations = {"Cascanto.app": (155, 182), "Applications": (485, 182)}
icon_size = 112
text_size = 14
