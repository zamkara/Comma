"""Write website/package.json from the lockfile when the public source lacks it.

The public Comma sync omits website/, but systems/Dockerfile copies
website/package.json and pnpm --frozen-lockfile expects the workspace
importer to match. The stub repeats the importer's specifiers exactly.
"""
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
target = root / "website" / "package.json"
if target.exists():
    sys.exit(0)

lines = (root / "pnpm-lock.yaml").read_text().splitlines()
start = lines.index("  website:")
pkg = {"name": "website", "private": True}
section = name = None
for line in lines[start + 1:]:
    indent = len(line) - len(line.lstrip())
    if line.strip() and indent <= 2:
        break
    text = line.strip()
    if indent == 4:
        section = text.rstrip(":")
        pkg.setdefault(section, {})
    elif indent == 6:
        name = text.rstrip(":").strip("'")
    elif indent == 8 and text.startswith("specifier:"):
        pkg[section][name] = text.split(":", 1)[1].strip().strip("'")

target.parent.mkdir(exist_ok=True)
target.write_text(json.dumps(pkg, indent=2) + "\n")
print(f"wrote {target}")
