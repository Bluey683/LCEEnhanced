"""
generate_assets.py
Generates the minimum required UWP placeholder assets for LCE.Xbox.
Run once before opening the solution if you don't have real artwork yet.
Requires: pip install Pillow
"""

from PIL import Image, ImageDraw
import os

ASSETS_DIR = os.path.join(os.path.dirname(__file__), "LCE.Xbox", "Assets")
os.makedirs(ASSETS_DIR, exist_ok=True)

BG  = (30, 30, 30, 255)   # dark grey background
FG  = (0, 200, 80, 255)   # green text

ASSETS = {
    "Square44x44Logo.png":    (44,  44),
    "Square150x150Logo.png":  (150, 150),
    "Wide310x150Logo.png":    (310, 150),
    "StoreLogo.png":          (50,  50),
    "SplashScreen.png":       (620, 300),
}

for filename, (w, h) in ASSETS.items():
    img = Image.new("RGBA", (w, h), BG)
    draw = ImageDraw.Draw(img)
    label = "LCE"
    draw.text((w // 2 - 10, h // 2 - 8), label, fill=FG)
    path = os.path.join(ASSETS_DIR, filename)
    img.save(path)
    print(f"  Created {filename} ({w}x{h})")

print("Assets generated.")
