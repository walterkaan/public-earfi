"""Build the RoomCast app icon.

The artwork is Critiquito's Midnight & Brass design: an ivory house and
headphones with brass arcs on a navy gradient. The sources are SVGs in design/:
design/icon-midnight-brass.svg, plus slightly simplified versions for the
smallest sizes (design/icon-midnight-brass-small32.svg at 32 px and
design/icon-midnight-brass-small16.svg at 16 px).

python3 scripts/make_icon.py --generate renders the macOS AppIcon set with
rsvg-convert (Linux or Mac). The committed PNGs are what builds use.

python3 scripts/make_icon.py build/AppIcon.icns packs that set with iconutil.
The bundle loads the icns via CFBundleIconFile. The asset catalog is the
source of the sizes; actool is not used, because it would mask the squircle
a second time.
"""

import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "design" / "icon-room-source.jpg"
APPICON = (
    ROOT
    / "Sources"
    / "PublicEarFi"
    / "Resources"
    / "Assets.xcassets"
    / "AppIcon.appiconset"
)

# Pixel size -> iconutil / asset-catalog filenames.
SIZES = {
    16: ["icon_16x16.png"],
    32: ["icon_16x16@2x.png", "icon_32x32.png"],
    64: ["icon_32x32@2x.png"],
    128: ["icon_128x128.png"],
    256: ["icon_128x128@2x.png", "icon_256x256.png"],
    512: ["icon_256x256@2x.png", "icon_512x512.png"],
    1024: ["icon_512x512@2x.png"],
}


def generate() -> None:
    rsvg = shutil.which("rsvg-convert")
    if rsvg is None:
        raise SystemExit("rsvg-convert is required (install librsvg)")
    full = ROOT / "design" / "icon-midnight-brass.svg"
    small = {
        16: ROOT / "design" / "icon-midnight-brass-small16.svg",
        32: ROOT / "design" / "icon-midnight-brass-small32.svg",
    }
    APPICON.mkdir(parents=True, exist_ok=True)
    for size, names in SIZES.items():
        source = small.get(size, full)
        for name in names:
            subprocess.run(
                [rsvg, "-w", str(size), "-h", str(size), str(source), "-o", str(APPICON / name)],
                check=True,
            )
    print(APPICON)


def pack(destination: Path) -> None:
    missing = [name for names in SIZES.values() for name in names if not (APPICON / name).is_file()]
    if missing:
        raise SystemExit("AppIcon set is missing " + ", ".join(missing))
    iconutil = shutil.which("iconutil")
    if iconutil is None:
        raise SystemExit("iconutil is required to build AppIcon.icns")
    destination.parent.mkdir(parents=True, exist_ok=True)
    iconset = destination.with_suffix(".iconset")
    if iconset.exists():
        shutil.rmtree(iconset)
    iconset.mkdir(parents=True)
    for names in SIZES.values():
        for name in names:
            shutil.copyfile(APPICON / name, iconset / name)
    subprocess.run(
        [iconutil, "-c", "icns", str(iconset), "-o", str(destination)],
        check=True,
    )
    shutil.rmtree(iconset)
    print(destination)


def main() -> None:
    if len(sys.argv) > 1 and sys.argv[1] == "--generate":
        generate()
        return
    destination = Path(sys.argv[1] if len(sys.argv) > 1 else "AppIcon.icns")
    pack(destination)


if __name__ == "__main__":
    main()
