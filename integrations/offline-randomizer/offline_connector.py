from pathlib import Path
import subprocess
import sys
import argparse
import hashlib

root = Path(__file__).resolve().parent
php = root / "php-8.1.33-nts-Win32-vs16-x64" / "php.exe"
base = root / "base-working.sfc"
seeds = root / "seeds"
seeds.mkdir(exist_ok=True)

parser = argparse.ArgumentParser(description="Generate an offline ALttPR seed")
parser.add_argument("--sword", choices=("assured", "randomized", "vanilla", "swordless"), default="randomized")
parser.add_argument("--world", choices=("open", "standard", "inverted"), default="open")
parser.add_argument("--hints", choices=("on", "off"), default="on")
parser.add_argument("--goal", choices=("ganon", "fast_ganon", "dungeons", "pedestal"), default="ganon")
parser.add_argument("--placement", choices=("basic", "advanced"), default="advanced")
parser.add_argument("--item-pool", choices=("normal", "hard", "expert"), default="normal")
parser.add_argument("--item-functionality", choices=("normal", "hard", "expert"), default="normal")
parser.add_argument("--dungeon-items", choices=("standard", "mc", "mcs", "full"), default="standard")
parser.add_argument("--accessibility", choices=("items", "locations", "none"), default="items")
parser.add_argument("--tower", choices=[str(n) for n in range(8)] + ["random"], default="7")
parser.add_argument("--ganon", choices=[str(n) for n in range(8)] + ["random"], default="7")
parser.add_argument("--spoiler", action="store_true")
parser.add_argument("--sprite", help="Path to a .zspr sprite file")
options = parser.parse_args()

if options.sprite:
    sprite = Path(options.sprite).resolve()
    if not sprite.is_file() or sprite.suffix.lower() != ".zspr":
        parser.error("Sprite must be an existing .zspr file")

args = [
    str(php), "artisan", "alttp:randomize", str(base), str(seeds),
    "--state=" + options.world, "--weapons=" + options.sword,
    "--hints=" + options.hints,
    "--goal=" + options.goal,
    "--item_placement=" + options.placement,
    "--item_pool=" + options.item_pool,
    "--item_functionality=" + options.item_functionality,
    "--dungeon_items=" + options.dungeon_items,
    "--accessibility=" + options.accessibility,
    "--crystals_tower=" + options.tower,
    "--crystals_ganon=" + options.ganon
]
if options.spoiler:
    args.append("--spoiler")
if options.sprite:
    args.append("--sprite=" + str(sprite))

result = subprocess.run(args, cwd=root, text=True, capture_output=True)

# Attach non-spoiler tracker settings to the newly generated seed. Never
# modify a seed or overwrite an existing sidecar. If anything is unclear,
# leave the tracker in its existing unknown-placement mode.
if result.returncode == 0:
    saved = [line[len("ROM Saved: "):].strip()
             for line in result.stdout.splitlines()
             if line.startswith("ROM Saved: ")]
    if len(saved) == 1:
        try:
            seed_path = Path(saved[0])
            if not seed_path.is_absolute():
                seed_path = root / seed_path
            seed_path = seed_path.resolve(strict=True)
            seed_path.relative_to(seeds.resolve(strict=True))
            if not seed_path.is_file() or seed_path.suffix.lower() != ".sfc":
                raise ValueError("The reported seed is not an SFC file")
            digest = hashlib.sha256()
            with seed_path.open("rb") as seed_file:
                for chunk in iter(lambda: seed_file.read(1024 * 1024), b""):
                    digest.update(chunk)
            sidecar = seed_path.with_name(seed_path.name + ".tracker-settings")
            with sidecar.open("x", encoding="ascii", newline="\n") as settings:
                settings.write("ALTTPR-TRACKER-SETTINGS-2\n")
                settings.write("sha256=" + digest.hexdigest() + "\n")
                settings.write("placement=" + options.placement + "\n")
                settings.write("dungeon_items=" + options.dungeon_items + "\n")
        except (OSError, ValueError) as exc:
            print("Tracker settings were not saved; any existing file will be verified before use:", exc, file=sys.stderr)

print(result.stdout, end="")
if result.stderr:
    print(result.stderr, file=sys.stderr, end="")
sys.exit(result.returncode)
