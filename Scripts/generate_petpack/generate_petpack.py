#!/usr/bin/env python3
"""
Automated Photo/Video -> PawMate PetPack v2 Generator Pipeline (Cat & Dog).

Pipeline stages:
  1. extract   : Normalize input photos and/or extract sharpest frames from input videos.
  2. keyframes : Generate pure-#FFFFFF studio 16:9 keyframes anchored to `idle.jpg` via `gemini-api image` (`gemini-nano-banana-3`).
  3. videos    : Generate first/last-frame interpolated action videos via `gemini-api video` (`gemini-omni-1.2-flash`).
  4. package   : Run `ane_repair_60fps.swift` (ANE frame-drop repair, Vision transparent cutout, Root-Motion),
                 extract fallback RGBA PNG sprites, auto-calibrate scales/offsets, and write `schemaVersion: 2` `manifest.json`.
  5. validate  : Decode `manifest.json` with the real Swift `PetPackManifest` parser and audit clips/sprites/edge clipping/IoU.

Also supports offline packaging of manually generated Google Flow videos: drop raw MP4s into
`<work-dir>/raw_videos/<clip>.mp4` and run `--stage package`!
"""

from __future__ import annotations

import argparse
import concurrent.futures
import copy
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
TEMPLATES_DIR = SCRIPT_DIR / "templates"
CACHE_DIR = SCRIPT_DIR / ".cache"
HELPER_SRC = SCRIPT_DIR / "pack_helper.swift"
ANE_SCRIPT = REPO_ROOT / "Scripts" / "ane_repair_60fps.swift"

IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".webp", ".heic", ".heif"}
VIDEO_EXTS = {".mp4", ".mov", ".m4v", ".avi", ".mkv"}
AUDIO_EXTS = {".m4a", ".wav", ".mp3", ".aiff", ".caf"}


def log(msg: str) -> None:
    print(msg, flush=True)


def warn(msg: str) -> None:
    print(f"[WARN] {msg}", file=sys.stderr, flush=True)


def die(msg: str, code: int = 1) -> None:
    print(f"[ERROR] {msg}", file=sys.stderr, flush=True)
    sys.exit(code)


def find_gemini_cli() -> str:
    found = shutil.which("gemini-api")
    if found:
        return found
    local_bin = Path.home() / ".local" / "bin" / "gemini-api"
    if local_bin.exists():
        return str(local_bin)
    die(
        "gemini-api CLI not found in PATH or ~/.local/bin/gemini-api.\n"
        "Install with: curl -fsSL https://raw.githubusercontent.com/google-gemini/gemini-api-cli/main/scripts/install.sh | bash"
    )


def ensure_ane_repair() -> Path:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    bin_path = CACHE_DIR / "ane_repair_60fps"
    if not bin_path.exists() or bin_path.stat().st_mtime < ANE_SCRIPT.stat().st_mtime:
        log(f"==> Compiling optimized ANE cutout tool {ANE_SCRIPT.name}...")
        subprocess.run(
            ["swiftc", "-O", "-suppress-warnings", str(ANE_SCRIPT), "-o", str(bin_path)],
            check=True,
        )
    return bin_path


def ensure_pack_helper() -> Path:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    bin_path = CACHE_DIR / "pack_helper"
    if (
        not bin_path.exists()
        or bin_path.stat().st_mtime < HELPER_SRC.stat().st_mtime
    ):
        log(f"==> Compiling native helper {HELPER_SRC.name}...")
        subprocess.run(
            ["swiftc", "-O", "-suppress-warnings", str(HELPER_SRC), "-o", str(bin_path)],
            check=True,
        )
    return bin_path


def ensure_manifest_validator() -> Path:
    CACHE_DIR.mkdir(parents=True, exist_ok=True)
    bin_path = CACHE_DIR / "manifest_validator"
    petpack_src = REPO_ROOT / "Sources" / "PawMate" / "PetPack.swift"
    sprite_src = REPO_ROOT / "Sources" / "PawMate" / "SpriteStore.swift"
    clip_src = REPO_ROOT / "Sources" / "PawMate" / "ClipStore.swift"
    sound_src = REPO_ROOT / "Sources" / "PawMate" / "SoundPlayer.swift"
    driver_src = CACHE_DIR / "manifest_validator_main.swift"

    driver_code = r"""import Foundation

@main
struct ManifestValidator {
    static func main() {
        guard CommandLine.arguments.count >= 2 else {
            fputs("Usage: manifest_validator <manifest.json>\n", stderr)
            exit(2)
        }
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        do {
            let data = try Data(contentsOf: url)
            let manifest = try JSONDecoder().decode(PetPackManifest.self, from: data)
            let summary: [String: Any] = [
                "ok": true,
                "schemaVersion": manifest.schemaVersion,
                "id": manifest.id,
                "species": manifest.species.rawValue,
                "displayName": manifest.displayName,
                "shortName": manifest.shortName,
                "treatLabel": manifest.treat.label,
                "treatClip": manifest.treat.clip,
                "customActions": manifest.resolvedCustomActions.map { $0.id },
                "windowPerch": manifest.capabilities.windowPerch,
                "wallClimb": manifest.capabilities.wallClimb
            ]
            let out = try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
            FileHandle.standardOutput.write(out)
            FileHandle.standardOutput.write(Data("\n".utf8))
        } catch {
            fputs("Swift PetPackManifest decode failed: \(error)\n", stderr)
            exit(1)
        }
    }
}
"""
    needs_write = not driver_src.exists() or driver_src.read_text() != driver_code
    if needs_write:
        driver_src.write_text(driver_code)

    latest_src_mtime = max(
        petpack_src.stat().st_mtime,
        sprite_src.stat().st_mtime,
        clip_src.stat().st_mtime,
        sound_src.stat().st_mtime,
        driver_src.stat().st_mtime,
    )
    if not bin_path.exists() or bin_path.stat().st_mtime < latest_src_mtime:
        log("==> Compiling Swift PetPackManifest schema validator...")
        subprocess.run(
            [
                "swiftc",
                "-O",
                "-suppress-warnings",
                str(petpack_src),
                str(sprite_src),
                str(clip_src),
                str(sound_src),
                str(driver_src),
                "-o",
                str(bin_path),
            ],
            check=True,
        )
    return bin_path


def run_helper(subcmd: str, *args: str) -> dict[str, Any]:
    helper = ensure_pack_helper()
    res = subprocess.run(
        [str(helper), subcmd, *args],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        die(f"pack_helper {subcmd} failed:\n{res.stderr.strip() or res.stdout.strip()}")
    return json.loads(res.stdout)


def load_template(species: str) -> dict[str, Any]:
    path = TEMPLATES_DIR / f"{species}.json"
    if not path.exists():
        avail = sorted(p.stem for p in TEMPLATES_DIR.glob("*.json"))
        die(f"Unknown species '{species}'. Available templates: {', '.join(avail)}")
    return json.loads(path.read_text(encoding="utf-8"))


def slugify_id(raw: str) -> str:
    s = re.sub(r"[^a-zA-Z0-9_-]+", "-", raw.strip().lower()).strip("-")
    if not s:
        die("Pack --id must contain at least one ASCII letter or digit.")
    return s


def tier_includes(item_tier: str, selected_tier: str) -> bool:
    if selected_tier == "full":
        return True
    return item_tier == "mvp"


def select_clips_and_keyframes(
    tpl: dict[str, Any], tier: str, clip_filter: set[str] | None
) -> tuple[list[dict[str, Any]], list[str]]:
    clips = [c for c in tpl["clips"] if tier_includes(c.get("tier", "mvp"), tier)]
    if clip_filter:
        all_by_name = {c["name"]: c for c in tpl["clips"]}
        unknown = sorted(clip_filter - set(all_by_name))
        if unknown:
            die(
                f"Unknown clip(s) for species '{tpl['species']}': {', '.join(unknown)}. "
                f"Valid: {', '.join(sorted(all_by_name))}"
            )
        clips = [c for c in tpl["clips"] if c["name"] in clip_filter]

    needed_kf: set[str] = set()
    for c in clips:
        needed_kf.add(c["firstKeyframe"])
        needed_kf.add(c["lastKeyframe"])

    # Resolve keyframe dependency chains (e.g., run_start -> walk_start -> idle)
    kfs = tpl["keyframes"]
    changed = True
    while changed:
        changed = False
        for k in list(needed_kf):
            base = kfs[k].get("base", "refs")
            if base != "refs" and base not in needed_kf:
                needed_kf.add(base)
                changed = True

    # Topological order: base='refs' first, then base='idle', then deeper
    ordered_kf: list[str] = []
    remaining = [k for k in kfs.keys() if k in needed_kf]
    while remaining:
        progressed = False
        for k in list(remaining):
            base = kfs[k].get("base", "refs")
            if base == "refs" or base in ordered_kf:
                ordered_kf.append(k)
                remaining.remove(k)
                progressed = True
        if not progressed:
            ordered_kf.extend(remaining)
            break

    return clips, ordered_kf


def check_gemini_auth(cli: str) -> None:
    res = subprocess.run([cli, "whoami", "-o", "json"], capture_output=True, text=True)
    raw = (res.stdout or "") + "\n" + (res.stderr or "")
    if res.returncode != 0 or '"authenticated":false' in raw.replace(" ", "").lower():
        die(
            "Gemini API credentials are not configured yet.\n"
            "Run one of the following in your terminal, then re-run this script:\n"
            "  1) gemini-api auth login\n"
            "  2) gemini-api configure --api-key \"<YOUR_API_KEY>\"\n"
            "  3) export GEMINI_API_KEY=\"<YOUR_API_KEY>\"\n"
            "(Or pass --dry-run to preview the full pipeline offline, or --stage package to package existing Flow MP4s.)"
        )


def format_prompt(raw: str, style: dict[str, str]) -> str:
    return (
        raw.replace("{identityLock}", style.get("identityLock", ""))
        .replace("{framingRule}", style.get("framingRule", ""))
        .replace("{backgroundRule}", style.get("backgroundRule", ""))
        .strip()
    )


# MARK: - Stage A: Extract & Normalize Reference Media

def stage_extract(inputs: list[Path], refs_dir: Path, dry_run: bool) -> list[Path]:
    log("\n==> [Stage A: extract] Preparing reference photos / video frames...")
    refs_dir.mkdir(parents=True, exist_ok=True)
    ref_files: list[Path] = []

    if not inputs:
        existing = sorted(
            p for p in refs_dir.iterdir() if p.is_file() and p.suffix.lower() in IMAGE_EXTS
        )
        if existing:
            log(f"  Reusing {len(existing)} existing reference image(s) in {refs_dir}")
            return existing
        die("No --input photos/videos provided and no existing images in refs/.")

    for idx, src in enumerate(inputs, start=1):
        if not src.exists():
            die(f"Input file not found: {src}")
        ext = src.suffix.lower()
        if ext in VIDEO_EXTS:
            log(f"  Extracting 3 sharpest frames from video: {src.name}")
            info = run_helper("extract-frames", str(src), str(refs_dir), "3")
            for f in info.get("frames", []):
                p = Path(f["path"])
                ref_files.append(p)
                log(
                    f"    -> {p.name} (t={f['time']}s, {f['width']}x{f['height']}, sharpness={f['sharpness']})"
                )
        elif ext in IMAGE_EXTS:
            dst = refs_dir / f"ref_photo_{idx:02d}.jpg"
            if ext in {".jpg", ".jpeg"}:
                shutil.copy2(src, dst)
            else:
                # Convert HEIC/PNG/WEBP cleanly to JPEG via macOS sips
                subprocess.run(
                    ["sips", "-s", "format", "jpeg", "-s", "formatOptions", "93", str(src), "--out", str(dst)],
                    check=True,
                    capture_output=True,
                )
            ref_files.append(dst)
            log(f"  Copied reference image: {src.name} -> {dst.name}")
        else:
            die(f"Unsupported input file type '{ext}' for {src}")

    if not ref_files:
        die("No reference frames produced.")
    # Cap at 4 reference images to keep image generation crisp and fast
    if len(ref_files) > 4:
        ref_files = ref_files[:4]
    log(f"  Ready with {len(ref_files)} reference image(s).")
    return ref_files


# MARK: - Stage B: Generate Studio Keyframes

def stage_keyframes(
    tpl: dict[str, Any],
    ordered_kf: list[str],
    refs: list[Path],
    kf_dir: Path,
    image_model: str,
    force: bool,
    dry_run: bool,
) -> dict[str, Path]:
    log(f"\n==> [Stage B: keyframes] Generating {len(ordered_kf)} studio 16:9 keyframes ({image_model})...")
    kf_dir.mkdir(parents=True, exist_ok=True)
    cli = find_gemini_cli()
    if not dry_run:
        check_gemini_auth(cli)

    style = tpl["studioStyle"]
    kfs_spec = tpl["keyframes"]
    paths: dict[str, Path] = {}

    for kf_name in ordered_kf:
        spec = kfs_spec[kf_name]
        out_path = kf_dir / f"{kf_name}.jpg"
        paths[kf_name] = out_path
        if out_path.exists() and not force and not dry_run:
            log(f"  [skip] {out_path.name} already exists (use --force to regenerate)")
            continue

        prompt = format_prompt(spec["prompt"], style)
        base = spec.get("base", "refs")
        cmd = [cli, "image", prompt, "-m", image_model]

        if base == "refs":
            for r in refs:
                cmd.extend(["-i", str(r)])
        else:
            base_path = paths.get(base, kf_dir / f"{base}.jpg")
            cmd.extend(["-i", str(base_path)])
            # Include primary original reference as Image 2 to reinforce exact coat/markings
            if refs:
                cmd.extend(["-i", str(refs[0])])

        cmd.extend(
            [
                "--aspect-ratio",
                "16:9",
                "--image-size",
                "2K",
                "--output-mime-type",
                "image/jpeg",
                "--out",
                str(out_path),
            ]
        )

        if dry_run:
            # Verify CLI flags offline when input files exist; otherwise print planned cmd
            log(f"  [dry-run] keyframe '{kf_name}' (base={base}) -> {out_path.name}")
            log(f"            prompt: {prompt[:130]}...")
            if base == "refs" and all(r.exists() for r in refs):
                chk = subprocess.run(cmd + ["--dry-run", "-o", "json"], capture_output=True, text=True)
                if chk.returncode != 0:
                    die(f"gemini-api image --dry-run validation failed for {kf_name}:\n{chk.stderr}")
                log("            gemini-api --dry-run schema check: OK")
            continue

        log(f"  Generating keyframe '{kf_name}' -> {out_path.name} ...")
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0 or not out_path.exists():
            die(
                f"Keyframe generation failed for '{kf_name}':\n"
                f"stdout: {res.stdout.strip()}\nstderr: {res.stderr.strip()}"
            )
        log(f"  [ok] {out_path.name} ({out_path.stat().st_size // 1024} KB)")

    return paths


# MARK: - Stage C: Generate Action Videos

def stage_videos(
    clips: list[dict[str, Any]],
    kf_dir: Path,
    raw_dir: Path,
    video_model: str,
    resolution: str,
    concurrency: int,
    force: bool,
    dry_run: bool,
) -> list[Path]:
    log(
        f"\n==> [Stage C: videos] Generating {len(clips)} action video(s) "
        f"via {video_model} ({resolution}, concurrency={concurrency})..."
    )
    raw_dir.mkdir(parents=True, exist_ok=True)
    cli = find_gemini_cli()
    if not dry_run:
        check_gemini_auth(cli)

    def run_one(clip: dict[str, Any]) -> tuple[str, Path, str]:
        name = clip["name"]
        out_mp4 = raw_dir / f"{name}.mp4"
        if out_mp4.exists() and not force and not dry_run:
            return (name, out_mp4, "skipped")

        first_kf = kf_dir / f"{clip['firstKeyframe']}.jpg"
        last_kf = kf_dir / f"{clip['lastKeyframe']}.jpg"
        dur_s = int(clip.get("durationSeconds", 6))
        body = json.dumps(
            {
                "response_format": {
                    "type": "video",
                    "aspect_ratio": "16:9",
                    "resolution": resolution,
                    "duration": f"{dur_s}s",
                }
            },
            separators=(",", ":"),
        )
        cmd = [
            cli,
            "video",
            clip["prompt"],
            "-m",
            video_model,
            "-i",
            str(first_kf),
            "-i",
            str(last_kf),
            "--body",
            body,
            "--poll-timeout",
            "15m",
            "--out",
            str(out_mp4),
        ]

        if dry_run:
            log(
                f"  [dry-run] clip '{name}' ({dur_s}s, {clip['firstKeyframe']} -> {clip['lastKeyframe']}) "
                f"-> {out_mp4.name}"
            )
            log(f"            flags: mode={clip['mode']} fps={clip['fps']} {' '.join(clip.get('flags', []))}")
            if first_kf.exists() and last_kf.exists():
                chk = subprocess.run(cmd + ["--dry-run", "-o", "json"], capture_output=True, text=True)
                if chk.returncode != 0:
                    die(f"gemini-api video --dry-run failed for {name}:\n{chk.stderr}")
                log("            gemini-api --dry-run schema check: OK")
            return (name, out_mp4, "dry-run")

        if not first_kf.exists() or not last_kf.exists():
            raise RuntimeError(f"Missing keyframes for '{name}': {first_kf} / {last_kf}")

        t0 = time.time()
        log(f"  [start] {name}.mp4 ({dur_s}s, {clip['firstKeyframe']} -> {clip['lastKeyframe']})...")
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0 or not out_mp4.exists():
            raise RuntimeError(
                f"Video generation failed for '{name}':\n"
                f"stdout: {res.stdout.strip()}\nstderr: {res.stderr.strip()}"
            )
        dt = time.time() - t0
        log(f"  [done]  {name}.mp4 ({out_mp4.stat().st_size // 1024} KB in {dt:.1f}s)")
        return (name, out_mp4, "generated")

    outputs: list[Path] = []
    if dry_run or concurrency <= 1:
        for clip in clips:
            _, p, status = run_one(clip)
            if status == "skipped":
                log(f"  [skip] {p.name} already exists (use --force to regenerate)")
            outputs.append(p)
    else:
        errors: list[str] = []
        with concurrent.futures.ThreadPoolExecutor(max_workers=concurrency) as ex:
            futs = {ex.submit(run_one, c): c["name"] for c in clips}
            for fut in concurrent.futures.as_completed(futs):
                cname = futs[fut]
                try:
                    _, p, status = fut.result()
                    if status == "skipped":
                        log(f"  [skip] {p.name} already exists")
                    outputs.append(p)
                except Exception as exc:
                    errors.append(f"{cname}: {exc}")
        if errors:
            die("One or more video generations failed:\n" + "\n".join(errors))
    return outputs


# MARK: - Stage D: Package (ANE Matting + Fallback Sprites + Auto-Calibration + Manifest v2)

def stage_package(
    tpl: dict[str, Any],
    selected_clips: list[dict[str, Any]],
    pack_id: str,
    short_name: str,
    display_name: str,
    raw_dir: Path,
    pack_dir: Path,
    sound_file: Path | None,
    clip_filter: set[str] | None,
    force: bool,
    dry_run: bool,
) -> Path:
    log(f"\n==> [Stage D: package] Processing raw videos -> PetPack v2 at {pack_dir}...")
    if not ANE_SCRIPT.exists():
        die(f"Required ANE processing script missing: {ANE_SCRIPT}")

    clips_out = pack_dir / "Clips"
    sprites_out = pack_dir / "Sprites"
    sounds_out = pack_dir / "Sounds"

    clip_specs_by_name = {c["name"]: c for c in tpl["clips"]}
    available_raws = sorted(
        p for p in raw_dir.glob("*.mp4") if p.is_file()
    ) if raw_dir.exists() else []

    if clip_filter:
        available_raws = [p for p in available_raws if p.stem in clip_filter]

    if dry_run:
        log(f"  [dry-run] Would process {len(selected_clips)} raw MP4(s) from {raw_dir} using {ANE_SCRIPT.name}:")
        for c in selected_clips:
            flags = list(c.get("flags", [])) + [f"--fps={c.get('fps', 60)}"]
            log(f"    {c['name']}.mp4 -> Clips/{c['name']}.mov (mode={c['mode']}, {' '.join(flags)})")
        log(f"  [dry-run] Would extract fallback RGBA sprites -> {sprites_out}")
        log(f"  [dry-run] Would calibrate clipScales/clipOffsetsY & write v2 manifest -> {pack_dir / 'manifest.json'}")
        return pack_dir

    if not available_raws:
        die(
            f"No raw .mp4 files found in {raw_dir}.\n"
            f"Either run without skipping video generation, or drop raw Flow/Omni MP4s (e.g. idle.mp4, walk.mp4, sleep.mp4) into {raw_dir}."
        )

    clips_out.mkdir(parents=True, exist_ok=True)
    sprites_out.mkdir(parents=True, exist_ok=True)
    ane_bin = ensure_ane_repair()

    # 1. Process each raw MP4 with compiled ane_repair_60fps
    for raw_mp4 in available_raws:
        name = raw_mp4.stem
        out_mov = clips_out / f"{name}.mov"
        if out_mov.exists() and not force:
            log(f"  [skip] Clips/{out_mov.name} already exists (use --force to re-encode)")
            continue

        spec = clip_specs_by_name.get(name, {})
        mode = spec.get("mode", "natural")
        fps = int(spec.get("fps", 60))
        flags = list(spec.get("flags", ["--native-frames", "--smooth-alpha"]))
        if not any(f.startswith("--fps=") for f in flags):
            flags.append(f"--fps={fps}")
        last_kf_name = spec.get("lastKeyframe")
        if last_kf_name and not any(f.startswith("--end-keyframe=") for f in flags):
            kf_path = raw_dir.parent / "keyframes" / f"{last_kf_name}.jpg"
            if kf_path.exists():
                flags.append(f"--end-keyframe={kf_path}")

        probe = run_helper("probe-video", str(raw_mp4))
        src_dur = max(0.5, float(probe.get("duration", spec.get("durationSeconds", 6.0))))
        target_dur = src_dur if "--native-frames" in flags else float(
            spec.get("targetDurationSeconds", spec.get("durationSeconds", min(6.0, src_dur)))
        )

        cmd = [
            str(ane_bin),
            str(raw_mp4),
            str(out_mov),
            "0",
            "0",
            f"{target_dur:.2f}",
            mode,
            *flags,
        ]
        log(f"  Encoding {raw_mp4.name} -> Clips/{out_mov.name} (mode={mode}, fps={fps}, {' '.join(flags)})...")
        res = subprocess.run(cmd, capture_output=True, text=True)
        if res.returncode != 0 or not out_mov.exists():
            die(
                f"ane_repair_60fps.swift failed for {raw_mp4.name}:\n"
                f"stdout: {res.stdout[-1500:]}\nstderr: {res.stderr[-1500:]}"
            )
        log(f"  [ok] Clips/{out_mov.name} ({out_mov.stat().st_size // 1024} KB)")

    # 2. Extract fallback transparent PNG sprites from matted clips
    sprite_map = {}
    for c in tpl["clips"]:
        if c.get("fallbackSprite"):
            sprite_map[c["name"]] = c["fallbackSprite"]
    sprite_res = run_helper(
        "extract-sprites",
        str(clips_out),
        str(sprites_out),
        json.dumps(sprite_map),
    )
    log(f"  Extracted fallback sprites: {', '.join(sprite_res.get('written', []))}")

    # 3. Copy optional sound file
    bundled_voice: str | None = None
    if sound_file is not None:
        if not sound_file.exists():
            die(f"Sound file not found: {sound_file}")
        if sound_file.suffix.lower() not in AUDIO_EXTS:
            die(f"Unsupported sound format '{sound_file.suffix}'. Supported: {', '.join(sorted(AUDIO_EXTS))}")
        sounds_out.mkdir(parents=True, exist_ok=True)
        dst_snd = sounds_out / sound_file.name
        shutil.copy2(sound_file, dst_snd)
        bundled_voice = dst_snd.name
        log(f"  Bundled voice sound: Sounds/{bundled_voice}")

    # 4. Audit & auto-calibrate scales / offsets
    audit = run_helper("audit-pack", str(pack_dir))
    present_clips = {c["name"]: c for c in audit.get("clips", []) if "error" not in c}
    present_sprites = {s["name"] for s in audit.get("sprites", [])}
    present_sounds = audit.get("sounds", [])

    # 5. Assemble schemaVersion 2 manifest.json
    manifest = copy.deepcopy(tpl["manifestDefaults"])
    manifest["schemaVersion"] = 2
    manifest["id"] = pack_id
    manifest["species"] = tpl["species"]
    manifest["displayName"] = display_name
    manifest["shortName"] = short_name

    # Voice file
    if bundled_voice:
        manifest["sound"]["voiceFile"] = bundled_voice
    elif present_sounds:
        manifest["sound"]["voiceFile"] = present_sounds[0]

    # Filter customActions to those backed by available clips (or fallback-allowed)
    active_custom_actions: list[dict[str, Any]] = []
    for action in tpl.get("customActions", []):
        variants = action.get("variants") or []
        if variants:
            kept_variants = [v for v in variants if v["clip"] in present_clips]
            if kept_variants:
                a_copy = copy.deepcopy(action)
                a_copy["variants"] = kept_variants
                a_copy["clip"] = kept_variants[0]["clip"]
                active_custom_actions.append(a_copy)
        else:
            if action["clip"] in present_clips or not action.get("requiresClip", True):
                active_custom_actions.append(copy.deepcopy(action))
    manifest["customActions"] = active_custom_actions

    # Capabilities derived strictly from species defaults + actual available clips/sprites
    caps = manifest["capabilities"]
    if tpl["species"] == "cat":
        caps["windowPerch"] = ("perch" in present_clips) or ("perch" in present_sprites)
        caps["wallClimb"] = "wall_climb" in present_clips
        caps["groom"] = any(a["id"] == "groom" for a in active_custom_actions)
        caps["belly"] = any(a["id"] == "belly" for a in active_custom_actions)
        caps["tablet"] = any(a["id"] == "ipad" for a in active_custom_actions)
    else:
        caps["windowPerch"] = False
        caps["wallClimb"] = False
        caps["groom"] = False
        caps["belly"] = False
        caps["tablet"] = False

    # Rendering auto-calibration
    rendering = manifest["rendering"]
    full_height_clips: list[str] = []
    clip_scales: dict[str, float] = {}
    clip_offsets_y: dict[str, float] = {}

    idle_rep = present_clips.get("idle")
    idle_is_full_height = bool(idle_rep and (
        "--full-height" in clip_specs_by_name.get("idle", {}).get("flags", [])
        or idle_rep.get("isFullHeight", False)
    ))
    if idle_rep and "first" in idle_rep:
        idle_foot = float(idle_rep["first"].get("footMarginFrac", 0.04))
        rendering["defaultGroundHang"] = round(max(0.020, min(0.120, idle_foot - 0.008)), 3)

    for cname, crep in sorted(present_clips.items()):
        if cname == "idle":
            continue
        spec = clip_specs_by_name.get(cname, {})
        spec_flags = spec.get("flags", [])
        is_full_h = ("--full-height" in spec_flags) or bool(crep.get("isFullHeight", False))
        # When idle itself uses --full-height, all --full-height clips already share idle's exact
        # camera zoom and floor baseline, so only apply clipScale/clipOffsetY if a clip actually drifts!
        if idle_is_full_height:
            if spec.get("calibrateToIdle"):
                sc = float(crep.get("suggestedScale", 1.0))
                oy = float(crep.get("suggestedOffsetY", 0.0))
                if abs(sc - 1.0) >= 0.03:
                    clip_scales[cname] = round(sc, 3)
                if abs(oy) >= 0.012:
                    clip_offsets_y[cname] = round(oy, 3)
            continue

        if spec.get("calibrateToIdle"):
            sc = float(crep.get("suggestedScale", 1.0))
            oy = float(crep.get("suggestedOffsetY", 0.0))
            if abs(sc - 1.0) >= 0.02:
                clip_scales[cname] = round(sc, 3)
            if abs(oy) >= 0.008:
                clip_offsets_y[cname] = round(oy, 3)
        elif is_full_h:
            full_height_clips.append(cname)
            skip_scale = ("_to_" in cname) or cname.startswith("sleep") or cname.startswith("belly")
            sc = float(crep.get("suggestedScale", 1.0))
            if not skip_scale and abs(sc - 1.0) >= 0.04:
                clip_scales[cname] = round(sc, 3)

    rendering["fullHeightClips"] = sorted(full_height_clips)
    rendering["clipScales"] = clip_scales
    rendering["clipOffsetsY"] = clip_offsets_y

    manifest_path = pack_dir / "manifest.json"
    manifest_path.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    log(
        f"  Wrote {manifest_path} "
        f"(species={manifest['species']}, treat={manifest['treat']['clip']}, "
        f"customActions={[a['id'] for a in active_custom_actions]}, "
        f"clips={len(present_clips)}, sprites={len(present_sprites)})"
    )
    return pack_dir


# MARK: - Stage E: Validate PetPack (Swift Schema Decode + Visual QA Audit)

def stage_validate(pack_dir: Path) -> bool:
    log(f"\n==> [Stage E: validate] Auditing PetPack at {pack_dir}...")
    manifest_path = pack_dir / "manifest.json"
    if not manifest_path.exists():
        die(f"manifest.json not found in {pack_dir}")

    # 1. Decode with the ACTUAL Swift PetPackManifest implementation
    validator = ensure_manifest_validator()
    res = subprocess.run([str(validator), str(manifest_path)], capture_output=True, text=True)
    if res.returncode != 0:
        print(f"  [FAIL] Swift PetPackManifest decode failed:\n{res.stderr}", file=sys.stderr)
        return False
    decoded = json.loads(res.stdout)
    log(
        f"  [PASS] Swift PetPackManifest decode: id='{decoded['id']}' schemaVersion={decoded['schemaVersion']} "
        f"species={decoded['species']} treat='{decoded['treatLabel']}' ({decoded['treatClip']}) "
        f"customActions={decoded['customActions']}"
    )

    # 2. Audit clips, sprites, alpha, edge clipping, loop IoU
    audit = run_helper("audit-pack", str(pack_dir))
    clips = audit.get("clips", [])
    sprites = audit.get("sprites", [])
    sprite_names = {s["name"] for s in sprites}
    clip_map = {c["name"]: c for c in clips}

    errors: list[str] = []
    warnings: list[str] = []

    if "idle" not in sprite_names:
        errors.append("Missing required fallback sprite: Sprites/idle.png")
    if "idle" not in clip_map:
        warnings.append("Missing Clips/idle.mov (will run sprite-only fallback)")

    treat_clip = decoded.get("treatClip")
    if treat_clip and treat_clip not in clip_map:
        warnings.append(f"Treat clip '{treat_clip}.mov' not found in Clips/ (will fallback to sprite bounce)")

    manifest_raw = json.loads(manifest_path.read_text(encoding="utf-8"))
    for act in manifest_raw.get("customActions", []):
        if act.get("requiresClip", True) and act.get("clip") not in clip_map:
            warnings.append(f"Custom action '{act['id']}' clip '{act.get('clip')}.mov' missing from Clips/")

    # Audit Hub-and-Spoke transition bridge completeness so no posture change falls back to abrupt crossfades
    bridge_pairs: list[tuple[str, str, str]] = [
        ("idle", "walk", "idle_to_walk"),
        ("walk", "idle", "walk_to_idle"),
        ("walk", "run", "walk_to_run"),
        ("run", "walk", "run_to_walk"),
        ("idle", "sleep", "idle_to_sleep"),
        ("sleep", "idle", "sleep_to_idle"),
    ]
    if "belly" in clip_map:
        bridge_pairs.extend([("idle", "belly", "idle_to_belly"), ("belly", "idle", "belly_to_idle")])
    missing_bridges = [
        b for (a, c, b) in bridge_pairs if a in clip_map and c in clip_map and b not in clip_map
    ]
    if missing_bridges:
        warnings.append(
            f"Missing Hub-and-Spoke transition bridge(s): {', '.join(missing_bridges)} "
            f"(posture changes will fall back to crossfade)"
        )
    else:
        log("  [PASS] Hub-and-Spoke transition bridges: 100% complete for all present posture hubs!")

    log(f"  Clips ({len(clips)}), Sprites ({len(sprites)}), Sounds ({len(audit.get('sounds', []))}):")
    for c in clips:
        if "error" in c:
            errors.append(f"Clip '{c['name']}.mov': {c['error']}")
            continue
        mx = c.get("maxClips", [0, 0, 0, 0])
        edge_sum = sum(mx)
        tag = "OK  "
        if edge_sum > 25 and c["name"] not in {"perch", "wall_climb", "drag"}:
            tag = "WARN"
            warnings.append(f"Clip '{c['name']}.mov' has edge clipping pixels T/B/L/R={mx}")
        if c["first"]["opaquePixels"] < 500:
            tag = "FAIL"
            errors.append(f"Clip '{c['name']}.mov' frame 0 appears empty/transparent")
        idle_iou = c.get("firstVsIdleIoU")
        idle_str = f"idleIoU={idle_iou*100:.1f}%" if idle_iou is not None else "idleIoU=n/a"
        log(
            f"    [{tag}] {c['name']:<20} {c['frameCount']:>3}f @ {c['fps']:>5.1f}fps "
            f"({c['duration']:.2f}s) hFrac={c['first']['heightFrac']:.3f} "
            f"loopIoU={c['loopIoU']*100:>5.1f}% {idle_str:<14} edgeClips={mx}"
        )

    for w in warnings:
        warn(w)
    for e in errors:
        print(f"  [FAIL] {e}", file=sys.stderr)

    if errors:
        log(f"==> Validation FAILED ({len(errors)} error(s), {len(warnings)} warning(s)).")
        return False
    log(f"==> Validation PASSED ({len(warnings)} warning(s)).")
    return True


def stage_flow_prep(
    tpl: dict[str, Any],
    pack_id: str,
    display_name: str,
    ordered_kf: list[str],
    selected_clips: list[dict[str, Any]],
    refs: list[Path],
    work_dir: Path,
    kf_dir: Path,
    raw_dir: Path,
) -> tuple[Path, Path]:
    log("\n==> [Flow Prep] Generating Google Flow job sheet & machine spec (zero API key)...")
    kf_dir.mkdir(parents=True, exist_ok=True)
    raw_dir.mkdir(parents=True, exist_ok=True)
    style = tpl["studioStyle"]
    kfs_spec = tpl["keyframes"]

    kf_jobs = []
    for kf_name in ordered_kf:
        spec = kfs_spec[kf_name]
        base = spec.get("base", "refs")
        prompt = format_prompt(spec["prompt"], style)
        input_files = [str(r) for r in refs] if base == "refs" else [
            str(kf_dir / f"{base}.jpg"),
            *([str(refs[0])] if refs else []),
        ]
        kf_jobs.append(
            {
                "name": kf_name,
                "base": base,
                "aspectRatio": "16:9",
                "inputs": input_files,
                "outputPath": str(kf_dir / f"{kf_name}.jpg"),
                "exists": (kf_dir / f"{kf_name}.jpg").exists(),
                "prompt": prompt,
            }
        )

    video_jobs = []
    for clip in selected_clips:
        name = clip["name"]
        out_mp4 = raw_dir / f"{name}.mp4"
        video_jobs.append(
            {
                "name": name,
                "mode": "frames_to_video",
                "aspectRatio": "16:9",
                "durationSeconds": int(clip.get("durationSeconds", 6)),
                "firstKeyframe": clip["firstKeyframe"],
                "lastKeyframe": clip["lastKeyframe"],
                "firstFramePath": str(kf_dir / f"{clip['firstKeyframe']}.jpg"),
                "lastFramePath": str(kf_dir / f"{clip['lastKeyframe']}.jpg"),
                "outputPath": str(out_mp4),
                "exists": out_mp4.exists(),
                "prompt": clip["prompt"],
                "aneMode": clip["mode"],
                "aneFps": clip["fps"],
                "aneFlags": clip.get("flags", []),
            }
        )

    jobs_json = {
        "backend": "flow",
        "packId": pack_id,
        "displayName": display_name,
        "species": tpl["species"],
        "workDir": str(work_dir),
        "refs": [str(r) for r in refs],
        "keyframes": kf_jobs,
        "videos": video_jobs,
    }
    json_path = work_dir / "flow_jobs.json"
    json_path.write_text(json.dumps(jobs_json, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    md_lines = [
        f"# Google Flow 生成任务单 — {display_name} (`{pack_id}`)",
        "",
        f"- **物种模板**：`{tpl['species']}` | **零食**：{tpl['manifestDefaults']['treat']['label']} (`{tpl['manifestDefaults']['treat']['clip']}`)",
        f"- **参考素材目录**：`{work_dir / 'refs'}`（共 {len(refs)} 张，先上传到 Google Flow）",
        f"- **关键帧保存目录**：`{kf_dir}`",
        f"- **视频保存目录**：`{raw_dir}`",
        "",
        "## Phase 1：在 Flow 生成纯白底 16:9 关键帧（Image / Nano Banana）",
        "",
        "> 先生成 `idle.jpg` 锁定主体外观、毛色与相机距离，后续关键帧统一以 `idle.jpg` 为主参考图。",
        "",
    ]
    for i, kj in enumerate(kf_jobs, start=1):
        status = "✅ 已有" if kj["exists"] else "⬜ 待生成"
        ref_desc = "上传的参考图 (`refs/*`)" if kj["base"] == "refs" else f"`{kj['base']}.jpg` + 首张参考图"
        md_lines.extend(
            [
                f"### {i}. `{kj['name']}.jpg`（{status}）",
                f"- **参考图**：{ref_desc} | **比例**：`16:9`",
                f"- **Prompt**：",
                "```text",
                kj["prompt"],
                "```",
                "",
            ]
        )

    md_lines.extend(
        [
            "## Phase 2：在 Flow 生成动作视频（Frames to Video / 16:9）",
            "",
            "> 将下载后的 MP4 按下方文件名放入 `raw_videos/`，全部放齐（或先放部分）后运行 `--stage package --install` 即可自动抠图、校准并安装进 PawMate。",
            "",
        ]
    )
    for i, vj in enumerate(video_jobs, start=1):
        status = "✅ 已有" if vj["exists"] else "⬜ 待生成"
        md_lines.extend(
            [
                f"### {i}. `raw_videos/{vj['name']}.mp4`（{status}）",
                f"- **首帧**：`{vj['firstKeyframe']}.jpg` | **尾帧**：`{vj['lastKeyframe']}.jpg` | **比例**：`16:9`",
                f"- **Prompt**：",
                "```text",
                vj["prompt"],
                "```",
                "",
            ]
        )

    md_path = work_dir / "FLOW_JOB_SHEET.md"
    md_path.write_text("\n".join(md_lines), encoding="utf-8")
    log(f"  Wrote Flow job sheet : {md_path}")
    log(f"  Wrote Flow job JSON  : {json_path}")
    return md_path, json_path


def stage_status(
    ordered_kf: list[str],
    selected_clips: list[dict[str, Any]],
    refs_dir: Path,
    kf_dir: Path,
    raw_dir: Path,
    pack_dir: Path,
) -> None:
    refs = sorted(p.name for p in refs_dir.iterdir() if p.is_file() and p.suffix.lower() in IMAGE_EXTS) if refs_dir.exists() else []
    log(f"\n==> [Status] Refs ({len(refs)}): {', '.join(refs) if refs else '(none)'}")
    log("  Keyframes:")
    for k in ordered_kf:
        p = kf_dir / f"{k}.jpg"
        mark = "OK  " if p.exists() else "MISS"
        log(f"    [{mark}] keyframes/{k}.jpg")
    log("  Raw Videos -> Packaged Clips:")
    ready_raw = 0
    for c in selected_clips:
        name = c["name"]
        has_raw = (raw_dir / f"{name}.mp4").exists()
        has_mov = (pack_dir / "Clips" / f"{name}.mov").exists()
        if has_raw:
            ready_raw += 1
        r_mark = "OK  " if has_raw else "MISS"
        m_mark = "OK  " if has_mov else "----"
        log(f"    [raw:{r_mark}] [mov:{m_mark}] {name}")
    log(f"  Summary: {ready_raw}/{len(selected_clips)} raw MP4(s) ready in {raw_dir}")


def install_pack(pack_dir: Path, pack_id: str) -> Path:
    dest_root = Path.home() / "Library" / "Application Support" / "PawMate" / "Pets"
    dest_root.mkdir(parents=True, exist_ok=True)
    dest = dest_root / pack_id
    if dest.exists():
        shutil.rmtree(dest)
    shutil.copytree(pack_dir, dest)
    log(f"\n==> Installed PetPack '{pack_id}' -> {dest}")
    log("    Relaunch PawMate (or switch pets in menu bar) to see your new pet!")
    return dest


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(
        description="Generate a PawMate PetPack v2 (Cat or Dog) from pet photos and/or videos."
    )
    p.add_argument("--species", choices=["cat", "dog"], help="Pet species template ('cat' or 'dog').")
    p.add_argument("--sex", choices=["female", "male", "unspecified"], default="unspecified", help="Pet sex for anatomical accuracy in keyframes & video prompts ('female' or 'male').")
    p.add_argument("--id", dest="pack_id", help="ASCII pack folder ID (e.g. 'corgi-doudou', 'ragdoll-mimi').")
    p.add_argument("--name", dest="short_name", help="Pet short name shown in UI & visitor badge (e.g. '豆豆').")
    p.add_argument("--display-name", help="Optional full menu display name (default: '🐶 <name>' / '🐱 <name>').")
    p.add_argument(
        "--input",
        nargs="+",
        default=[],
        help="Input reference photo(s) (.jpg/.png/.heic/.webp) and/or video(s) (.mp4/.mov).",
    )
    p.add_argument("--sound", help="Optional pet voice audio file (.m4a/.wav/.mp3) to bundle in Sounds/.")
    p.add_argument(
        "--tier",
        choices=["mvp", "full"],
        default="mvp",
        help="Clip set tier: 'mvp' (fast 7-8 core clips) or 'full' (17 clips incl. bridges & extras).",
    )
    p.add_argument(
        "--clips",
        help="Optional comma-separated clip subset (e.g. 'idle,walk,eat_bone,shake_paw').",
    )
    p.add_argument(
        "--backend",
        choices=["flow", "gemini-api"],
        default="flow",
        help="Generation backend: 'flow' (default: Google Flow quota, zero API key) or 'gemini-api' (optional CLI API).",
    )
    p.add_argument(
        "--stage",
        choices=["all", "extract", "flow-prep", "status", "keyframes", "videos", "package", "validate"],
        default="all",
        help="Run the full pipeline or a single stage.",
    )
    p.add_argument("--work-dir", help="Working directory for refs/keyframes/raw_videos (default: PetPackWork/<id>).")
    p.add_argument("--out-dir", help="Output PetPack directory (default: <work-dir>/pack/<id>; or pack dir for --stage validate).")
    p.add_argument(
        "--extra-actions",
        help="Optional JSON file declaring pet-specific extra customActions, keyframes, and clips (auto-loaded from <work-dir>/extra_actions.json if present).",
    )
    p.add_argument(
        "--image-model",
        default="gemini-nano-banana-3",
        help="Gemini image model for studio keyframes (default: gemini-nano-banana-3).",
    )
    p.add_argument(
        "--video-model",
        default="gemini-omni-1.2-flash",
        help="Gemini video model for action clips (default: gemini-omni-1.2-flash).",
    )
    p.add_argument(
        "--resolution",
        choices=["360p", "720p", "1080p"],
        default="720p",
        help="Video generation resolution (default: 720p).",
    )
    p.add_argument("--concurrency", type=int, default=2, help="Parallel video generation workers (default: 2).")
    p.add_argument("--force", action="store_true", help="Overwrite existing generated keyframes/videos/clips.")
    p.add_argument("--install", action="store_true", help="Copy finished pack to ~/Library/Application Support/PawMate/Pets/<id>/.")
    p.add_argument("--dry-run", action="store_true", help="Preview exact prompts, clips, and validated CLI payloads offline without spending API credits.")
    return p.parse_args()


def main() -> None:
    args = parse_args()

    if args.stage == "validate":
        target = Path(args.out_dir).expanduser().resolve() if args.out_dir else None
        if not target:
            die("--stage validate requires --out-dir <path-to-petpack>")
        ok = stage_validate(target)
        sys.exit(0 if ok else 1)

    if not args.species:
        die("--species cat|dog is required.")
    if not args.pack_id:
        die("--id <pack-id> is required.")

    tpl = load_template(args.species)
    pack_id = slugify_id(args.pack_id)
    short_name = args.short_name or pack_id
    emoji = tpl["manifestDefaults"]["ui"]["statusBarEmoji"]
    display_name = args.display_name or f"{emoji} {short_name}"

    work_dir = (
        Path(args.work_dir).expanduser().resolve()
        if args.work_dir
        else (REPO_ROOT / "PetPackWork" / pack_id)
    )
    extra_actions_path = (
        Path(args.extra_actions).expanduser().resolve()
        if args.extra_actions
        else (work_dir / "extra_actions.json")
    )
    if extra_actions_path.exists():
        extra = json.loads(extra_actions_path.read_text(encoding="utf-8"))
        if args.sex == "unspecified" and extra.get("sex") in {"female", "male"}:
            args.sex = extra["sex"]
        for k, v in extra.get("keyframes", {}).items():
            tpl.setdefault("keyframes", {})[k] = v
        for section, override_key in [
            ("behavior", "behaviorOverrides"),
            ("rendering", "renderingOverrides"),
            ("ui", "uiOverrides"),
        ]:
            if override_key in extra and isinstance(extra[override_key], dict):
                tpl.setdefault("manifestDefaults", {}).setdefault(section, {}).update(extra[override_key])
        existing_act_idx = {a["id"]: i for i, a in enumerate(tpl.get("customActions", []))}
        for act in extra.get("customActions", []):
            if act["id"] in existing_act_idx:
                tpl["customActions"][existing_act_idx[act["id"]]] = act
            else:
                tpl.setdefault("customActions", []).append(act)
        existing_clip_idx = {c["name"]: i for i, c in enumerate(tpl.get("clips", []))}
        for clip in extra.get("clips", []):
            if clip["name"] in existing_clip_idx:
                tpl["clips"][existing_clip_idx[clip["name"]]] = clip
            else:
                tpl.setdefault("clips", []).append(clip)
        log(
            f"==> Loaded pet-specific extra actions from {extra_actions_path.name}: "
            f"{[a['id'] for a in extra.get('customActions', [])]}"
        )
    if args.sex == "female":
        female_note = (
            " Strictly a female dog with a completely smooth, clean, flat furry underline and belly "
            "(zero male anatomy)."
            if args.species == "dog"
            else " Strictly a female cat with a completely smooth fluffy belly."
        )
        tpl.setdefault("studioStyle", {})["identityLock"] = (
            tpl.get("studioStyle", {}).get("identityLock", "") + female_note
        ).strip()
        for clip in tpl.get("clips", []):
            p = clip.get("prompt", "")
            if "female" not in p.lower():
                clip["prompt"] = p.rstrip() + " Maintain exact female anatomy with a smooth clean furry belly underline."
    elif args.sex == "male":
        tpl.setdefault("studioStyle", {})["identityLock"] = (
            tpl.get("studioStyle", {}).get("identityLock", "") + f" Strictly a male {args.species}."
        ).strip()

    pack_dir = (
        Path(args.out_dir).expanduser().resolve()
        if args.out_dir
        else (work_dir / "pack" / pack_id)
    )
    refs_dir = work_dir / "refs"
    kf_dir = work_dir / "keyframes"
    raw_dir = work_dir / "raw_videos"

    clip_filter = (
        {c.strip() for c in args.clips.split(",") if c.strip()} if args.clips else None
    )
    selected_clips, ordered_kf = select_clips_and_keyframes(tpl, args.tier, clip_filter)

    log("==================================================================")
    log(f" PawMate PetPack v2 Generator — {display_name} ({pack_id})")
    log("==================================================================")
    log(f" Species    : {args.species}")
    log(f" Backend    : {args.backend}")
    log(f" Tier       : {args.tier} ({len(selected_clips)} clips, {len(ordered_kf)} keyframes)")
    log(f" Clips      : {', '.join(c['name'] for c in selected_clips)}")
    log(f" Treat      : {tpl['manifestDefaults']['treat']['label']} ({tpl['manifestDefaults']['treat']['clip']})")
    log(f" Work Dir   : {work_dir}")
    log(f" Output Pack: {pack_dir}")
    if args.dry_run:
        log(" Mode       : DRY-RUN (no API calls, no credits spent)")

    if args.stage == "status":
        stage_status(ordered_kf, selected_clips, refs_dir, kf_dir, raw_dir, pack_dir)
        return

    inputs = [Path(p).expanduser().resolve() for p in args.input]
    sound_path = Path(args.sound).expanduser().resolve() if args.sound else None

    refs: list[Path] = []
    if args.stage in {"all", "extract", "flow-prep"}:
        if inputs or not (refs_dir.exists() and any(p.suffix.lower() in IMAGE_EXTS for p in refs_dir.iterdir() if p.is_file())):
            refs = stage_extract(inputs, refs_dir, args.dry_run)
        else:
            refs = sorted(p for p in refs_dir.iterdir() if p.is_file() and p.suffix.lower() in IMAGE_EXTS)
            log(f"\n==> [Stage A: extract] Reusing {len(refs)} existing reference image(s) in {refs_dir}")
        if args.stage == "extract":
            return
    else:
        if refs_dir.exists():
            refs = sorted(p for p in refs_dir.iterdir() if p.is_file() and p.suffix.lower() in IMAGE_EXTS)

    if args.stage == "flow-prep" or (args.backend == "flow" and args.stage == "all"):
        md_path, json_path = stage_flow_prep(
            tpl, pack_id, display_name, ordered_kf, selected_clips, refs, work_dir, kf_dir, raw_dir
        )
        if args.stage == "flow-prep":
            return
        existing_raws = [p for p in raw_dir.glob("*.mp4") if p.is_file()] if raw_dir.exists() else []
        if not existing_raws and not args.dry_run:
            stage_status(ordered_kf, selected_clips, refs_dir, kf_dir, raw_dir, pack_dir)
            log(
                f"\n==> Next step (Google Flow):\n"
                f"    1. Follow {md_path} (or let Antigravity drive flow.google.com via {json_path})\n"
                f"       and save generated MP4s into {raw_dir}\n"
                f"    2. Then run local packaging (zero API needed):\n"
                f"       python3 Scripts/generate_petpack/generate_petpack.py \\\n"
                f"         --species {args.species} --id {pack_id} --name {short_name} \\\n"
                f"         --work-dir {work_dir} --stage package --install"
            )
            return

    if args.backend == "gemini-api" and args.stage in {"all", "keyframes"}:
        if not refs:
            if inputs:
                refs = stage_extract(inputs, refs_dir, args.dry_run)
            else:
                die(f"No reference images found in {refs_dir}; pass --input <photo/video>.")
        stage_keyframes(tpl, ordered_kf, refs, kf_dir, args.image_model, args.force, args.dry_run)
        if args.stage == "keyframes":
            return

    if args.backend == "gemini-api" and args.stage in {"all", "videos"}:
        stage_videos(
            selected_clips,
            kf_dir,
            raw_dir,
            args.video_model,
            args.resolution,
            args.concurrency,
            args.force,
            args.dry_run,
        )
        if args.stage == "videos":
            return

    if args.stage in {"all", "package"}:
        stage_package(
            tpl,
            selected_clips,
            pack_id,
            short_name,
            display_name,
            raw_dir,
            pack_dir,
            sound_path,
            clip_filter,
            args.force,
            args.dry_run,
        )

    if not args.dry_run and args.stage in {"all", "package"}:
        ok = stage_validate(pack_dir)
        if not ok:
            die("Pack validation failed — inspect warnings/errors above.")
        if args.install:
            install_pack(pack_dir, pack_id)
    elif args.dry_run:
        log("\n==> Dry-run complete!")


if __name__ == "__main__":
    main()
