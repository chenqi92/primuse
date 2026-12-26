#!/usr/bin/env python3
"""Run one named probe or a group, e.g. python3 scripts/smoke/run.py mac watch."""
import argparse
from dataclasses import dataclass
import os
from typing import Callable, Optional
import subprocess
import sys

import fixtures
from fixtures import HERE, KIT, ROOT, setting

BUILD = ROOT / "build/DeveloperWorkflow"
CACHE = BUILD / "macOS/ModuleCache.noindex"
WATCH = ROOT / "PrimuseWatchShared"
BUDGET = HERE / "ArtworkSmokeBudget.swift"


@dataclass(frozen=True)
class Probe:
    prepare: Optional[Callable] = None
    # Generated files are relative to the probe output folder.
    sources: tuple = ()
    output_env: str = ""
    use_fixture: bool = False


MAC = {
    "album-artwork-layers": Probe(fixtures.album_artwork_layers, (BUDGET,)),
    "album-browse-position": Probe(fixtures.album_browse_position, (
        "AlbumGridNavigationFixture.swift", "PMMotion.swift",
        KIT / "Interface/ScrollingControlSurfacePolicy.swift",
    ), "BROWSE_OUTPUT", use_fixture=True),
    "album-layout": Probe(fixtures.album_layout, (BUDGET, ROOT / "Primuse/Views/Components/MacWindowedRows.swift")),
    "artwork-decode": Probe(fixtures.artwork_decode, (BUDGET,)),
    "artwork-layout": Probe(fixtures.artwork_layout, (
        "CachedArtworkLayoutFixture.swift", "LyricsArtworkFlightFixture.swift",
        KIT / "Artwork/ArtworkContentLayout.swift", KIT / "SpokenWord/SpokenWordCoverLayout.swift",
        KIT / "Artwork/ArtworkCardGlowRenderer.swift", KIT / "Interface/NowPlaying/ArtworkCardLookPolicy.swift",
        KIT / "Interface/NowPlaying/ArtworkCardSheen.swift",
    ), "ARTWORK_OUTPUT", use_fixture=True),
    "artwork-lifetime": Probe(fixtures.artwork_lifetime, (BUDGET,)),
    "audiobook-layout": Probe(fixtures.audiobook_layout, ("Layout.swift",), "BOOK_LAYOUT_OUTPUT", use_fixture=True),
    "circular-widget": Probe(fixtures.circular_widget),
    "scroll-view-style": Probe(fixtures.scroll_view_style, ("PMScrollViewStyle.swift",), use_fixture=True),
    "spotlight-index": Probe(fixtures.spotlight_index, (
        KIT / "Integrations/SpotlightIndexPlanning.swift", KIT / "Integrations/SpotlightIndexRecovery.swift",
        KIT / "Integrations/SpotlightIndexLedger.swift",
        KIT / "Integrations/CarPlayListRefreshPolicy.swift",
    )),
    "window-chrome": Probe(fixtures.window_chrome),
}
WATCH_PROBES = {
    "watch-connection": Probe(fixtures.watch_connection, (WATCH / "WatchConnectionPresentation.swift",)),
    "watch-seek-dial-drag": Probe(sources=(WATCH / "WatchSeekDialDrag.swift",)),
    "watch-offline-storage": Probe(sources=(WATCH / "WatchOfflineMedia.swift", WATCH / "WatchOfflineLocalization.swift")),
}
SPECIAL = {
    "scan-continuation": HERE / "scan-continuation.sh",
    "ffmpeg-bridge": HERE.parent / "smoke-test-ffmpeg-bridge.sh",
}
SWIFT = {**MAC, **WATCH_PROBES}
GROUPS = {"mac": list(MAC), "watch": list(WATCH_PROBES), "all": [*SWIFT, *SPECIAL]}


def record_environment(output, inputs):
    with (output / "environment.txt").open("w") as stream:
        version = subprocess.run(["git", "-C", ROOT, "rev-parse", "HEAD"], capture_output=True, text=True)
        print(version.stdout.strip() or "non-git", file=stream, flush=True)
        for command in (["shasum", "-a", "256", *inputs], ["xcrun", "swiftc", "--version"], ["sw_vers"]):
            subprocess.run(command, stdout=stream, check=True)


def run(name, build_only, extra):
    print(f"== {name} ==", flush=True)
    if name in SPECIAL:
        env = dict(os.environ, SMOKE_BUILD_ONLY="1" if build_only else "0")
        subprocess.run(["bash", SPECIAL[name], *extra], check=True, env=env)
        return
    probe = SWIFT[name]
    stem = "".join(part.title() for part in name.split("-")) + "Smoke"
    output = setting("PRIMUSE_SMOKE_OUTPUT", BUILD) / stem
    if probe.output_env:
        output = setting(probe.output_env, output)
    output.mkdir(parents=True, exist_ok=True)
    binary = output / (name + "-smoke")
    cache = CACHE
    args = []
    if name == "spotlight-index":
        app = output / (stem + ".app")
        binary = app / "Contents/MacOS" / stem
        binary.parent.mkdir(parents=True, exist_ok=True)
        cache = setting("SPOTLIGHT_MODULE_CACHE", CACHE)
        args.append(output)
    inputs = probe.prepare(output) if probe.prepare else None
    if inputs:
        record_environment(output, inputs)
        args.append(output)
    fixture = HERE if probe.use_fixture or not probe.prepare else output
    sources = [output / p for p in probe.sources] + [fixture / (stem + ".swift")]
    swiftc = ["xcrun", "swiftc", "-swift-version", "6", "-parse-as-library"]
    subprocess.run([*swiftc, "-module-cache-path", cache, *sources, "-o", binary], check=True)
    if name == "spotlight-index":
        subprocess.run(["codesign", "--force", "--sign", "-", app], check=True)
        if os.environ.get("SPOTLIGHT_TYPECHECK_IOS") == "1":
            sdk = subprocess.check_output(["xcrun", "--sdk", "iphonesimulator", "--show-sdk-path"], text=True).strip()
            ios_cache = setting("SPOTLIGHT_IOS_MODULE_CACHE", BUILD / "iOSSimulator/ModuleCache.noindex")
            subprocess.run([*swiftc, "-typecheck", "-target", "arm64-apple-ios18.0-simulator",
                            "-sdk", sdk, "-module-cache-path", ios_cache, *sources], check=True)
    if not build_only:
        subprocess.run([binary, *args, *extra], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--list", action="store_true", help="list groups and individual probes")
    parser.add_argument("--build-only", action="store_true", help="compile without running probes")
    parser.add_argument("names", nargs="*", help="probe names or groups, default: mac")
    args = sys.argv[1:]
    extra = []
    if "--" in args:
        split = args.index("--")
        args, extra = args[:split], args[split + 1:]
    options = parser.parse_args(args)
    if options.list:
        for group in ("mac", "watch"):
            print(group, *GROUPS[group])
        print("special", *SPECIAL)
        print("all", *GROUPS["all"])
        return 0
    selected = dict.fromkeys(n for key in options.names or ["mac"] for n in GROUPS.get(key, [key]))
    invalid = selected.keys() - set(GROUPS["all"])
    if invalid:
        parser.error("unknown probe: " + ", ".join(sorted(invalid)))
    if extra and (len(selected) != 1 or next(iter(selected)) not in {"artwork-layout", *SPECIAL}):
        parser.error("arguments after -- require one of artwork-layout, scan-continuation or ffmpeg-bridge")
    failures = []
    for name in selected:
        try:
            run(name, options.build_only, extra)
        except (OSError, ValueError, subprocess.CalledProcessError) as error:
            failures.append(name)
            print(f"FAIL {name}: {error}", file=sys.stderr)
    print(f"{len(selected) - len(failures)}/{len(selected)} {'built' if options.build_only else 'passed'}")
    if failures:
        print("Failed:", ", ".join(failures), file=sys.stderr)
    return int(bool(failures))


if __name__ == "__main__":
    sys.exit(main())
