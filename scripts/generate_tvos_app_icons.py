#!/usr/bin/env python3
"""Build tvOS alternate icon stacks and previews from the retained artwork."""

import json
import shutil

import numpy as np
from PIL import Image

from generate_app_icon_assets import EXACT_ICONS, IOS_ASSETS, RAW_DIR, ROOT
from generate_brand_marks import build_marks, clear_edges, glyph_colour, load, soft_note_artwork
from generate_flat_brand_assets import landscape


TV_ASSETS = ROOT / "PrimuseTV/Resources/Assets.xcassets"
INFO = {"author": "xcode", "version": 1}


def write_json(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps({**data, "info": INFO}, indent=2) + "\n")


def save_preview(name, back, front):
    preview = f"{name}TVPreview"
    folder = TV_ASSETS / f"{preview}.imageset"
    folder.mkdir(exist_ok=True)
    back.paste(front, mask=front.getchannel("A"))
    back.save(folder / f"{preview}.png", optimize=True)
    write_json(folder / "Contents.json", {
        "images": [{"filename": f"{preview}.png", "idiom": "tv", "scale": "1x"}],
        "properties": {"compression-type": "lossy"},
    })


def save_stack(name, design, glyph, plate):
    # The top bar looks up the mark by the system's alternate icon name.
    shutil.copytree(IOS_ASSETS / f"{design}Mark.imageset",
                    TV_ASSETS / f"{name}Mark.imageset", dirs_exist_ok=True)
    stack = TV_ASSETS / f"{name}.imagestack"
    ground = plate.crop((0, 0, 1, plate.height))
    layers = {"Back": [], "Front": []}
    for scale in (1, 2):
        width, height = 400 * scale, 240 * scale
        back, front = landscape(glyph, ground, width, height, .56)
        for layer_name, image in [("Back", back), ("Front", front)]:
            imageset = stack / f"{layer_name}.imagestacklayer/Content.imageset"
            imageset.mkdir(parents=True, exist_ok=True)
            filename = f"{layer_name.lower()}_{width}.png"
            image.save(imageset / filename, optimize=True)
            layers[layer_name].append({"idiom": "tv", "filename": filename, "scale": f"{scale}x"})
        if scale == 2:
            save_preview(name, back, front)
    for layer_name, images in layers.items():
        layer = stack / f"{layer_name}.imagestacklayer"
        write_json(layer / "Contents.json", {})
        write_json(layer / "Content.imageset/Contents.json", {
            "images": images,
            "properties": {"compression-type": "lossy"},
        })
    write_json(stack / "Contents.json", {"layers": [
        {"filename": "Front.imagestacklayer"}, {"filename": "Back.imagestacklayer"}
    ]})


def save_mascot():
    # The supplied icon uses a different pose from the animation and sidebar.
    mono = ROOT / "Primuse/Resources-iOS/AppIcons/AppIconMascot.icon/Assets/Mono.png"
    mask = Image.open(mono).getchannel("A").point(lambda value: max(0, min(255, (value - 16) * 255 / 236)))
    for suffix, name in [("", "AppIconMascot"), ("-dark", "AppIconMascotDark")]:
        plate = Image.open(IOS_ASSETS / f"AppIconMascot.appiconset/AppIconMascot{suffix}.png").convert("RGB")
        glyph = plate.copy()
        glyph.putalpha(mask)
        save_stack(name, "AppIconMascot", glyph, plate)


def copy_preview(preview):
    source = IOS_ASSETS / f"{preview}.imageset"
    target = TV_ASSETS / source.name
    # Keep the TV catalog's compression settings when updating the artwork.
    if (target / "Contents.json").exists():
        for image in source.glob("*.png"):
            shutil.copyfile(image, target / image.name)
    else:
        shutil.copytree(source, target, dirs_exist_ok=True)


def main(only=None):
    marks = build_marks()
    for _, design, preview, light_file, dark_file, _ in EXACT_ICONS:
        if only is not None and design not in only:
            continue
        copy_preview(preview)
        light, dark = marks[design]
        for is_dark, source in [(False, light_file), (True, dark_file)]:
            if design == "AppIcon" and is_dark:
                # The existing dark primary stack and Top Shelf have their own generator.
                primary = TV_ASSETS / "AppIcon.brandassets/App Icon.imagestack"
                back = Image.open(primary / "Back.imagestacklayer/Content.imageset/back_800.png").convert("RGB")
                front = Image.open(primary / "Front.imagestacklayer/Content.imageset/front_800.png").convert("RGBA")
                save_preview(design, back, front)
                continue
            if design == "AppIcon20":
                # The shipped green plate is the light icon. Its white note is the dark sidebar mark.
                name = design + ("Dark" if is_dark else "")
                colour, alpha = light if is_dark else dark
                plate = soft_note_artwork(dark=is_dark)
            else:
                name = design + ("" if is_dark else "Light")
                colour, alpha = (dark or light) if is_dark else light
                if design == "AppIcon19" and not is_dark:
                    # The shared sidebar mark is red. The light icon needs the white note on red.
                    colour = glyph_colour(load("19-chris-muse"), alpha)
                plate = Image.open(RAW_DIR / source).convert("RGB")
            alpha = clear_edges(alpha)
            glyph = Image.fromarray(np.dstack([colour, alpha * 255]).clip(0, 255).astype(np.uint8))
            save_stack(name, design, glyph, plate)

    if only is None or "AppIconMascot" in only:
        copy_preview("AppIconMascotPreview")
        save_mascot()


if __name__ == "__main__":
    main()
