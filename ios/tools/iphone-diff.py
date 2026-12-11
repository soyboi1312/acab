#!/usr/bin/env python3
"""What an iPhone or iPad build can see of a change: the Swift diff under ios/ with every Mac
Catalyst fence read the iPhone way (iphone_source in firmware/tools/check-signature-drift.py).

    python3 ios/tools/iphone-diff.py [BASE]

Compares BASE (default HEAD) with the working tree. Files not yet tracked count as new, and a
renamed file shows as one file removed and one added. No output means nothing under ios/ changed
that an iPhone can see.

It errs toward showing too much. Only the plain `#if targetEnvironment(macCatalyst)` fence is read
as Mac only, so a change inside a compound one (`&& BLE_TRACE`) is printed although no iPhone
builds it. A changed file that is not Swift (JSON, a plist, project.yml) is named, not compared:
read that one by hand.
"""
import difflib, importlib.util, subprocess, sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("drift", ROOT / "firmware/tools/check-signature-drift.py")
drift = importlib.util.module_from_spec(spec)
spec.loader.exec_module(drift)


def git(*args):
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True)


base = sys.argv[1] if len(sys.argv) > 1 else "HEAD"
if git("rev-parse", "--verify", "--quiet", base + "^{commit}").returncode:
    sys.exit(f"iphone-diff: no such commit: {base}")
# -z: git quotes an unusual path otherwise, and a quoted name no longer ends in .swift.
changed = git("diff", base, "--name-only", "--no-renames", "-z", "--", "ios").stdout.split("\0")
untracked = git("ls-files", "--others", "--exclude-standard", "-z", "--", "ios").stdout.split("\0")
for f in sorted(set(changed + untracked) - {""}):
    if not f.endswith(".swift"):
        print(f"not Swift, not compared: {f}")
        continue
    old = git("show", f"{base}:{f}")  # fails for a file new since BASE: nothing to compare with
    path = ROOT / f
    new = path.read_text(encoding="utf-8") if path.exists() else ""
    sides = [drift.iphone_source(s).split("\n") for s in (old.stdout if old.returncode == 0 else "", new)]
    d = list(difflib.unified_diff(*sides, f"a/{f}", f"b/{f}", lineterm="", n=1))
    if d:
        print("\n".join(d))
