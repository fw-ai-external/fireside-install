#!/usr/bin/env python3
"""Kept for existing instructions and automation: runs install.py --workload batch.

New answers go to batch.install.tfvars.json, where this script always kept them. Answers that
install.py saved for a batch runtime in install.tfvars.json are reused.
"""

import json
import os
import sys
from pathlib import Path

LEGACY, CURRENT = "batch.install.tfvars.json", "install.tfvars.json"

for arg in sys.argv[1:]:
    if arg.split("=", 1)[0] in {"--workload", "--answers"}:
        sys.exit(f"setup-batch.py installs batch with its own answers file; run install.py for {arg}.")
directory = Path(__file__).resolve().parent
answers = LEGACY
if not (directory / LEGACY).exists() and (directory / CURRENT).exists():
    try:
        workload = json.loads((directory / CURRENT).read_text()).get("workload")
    except (OSError, ValueError, AttributeError) as exc:
        sys.exit(f"Can't read {directory / CURRENT}: {exc}")
    if workload != "batch":
        sys.exit(f"{directory / CURRENT} installs workload {workload or 'both'}; run install.py to keep using it.")
    answers = CURRENT
os.execv(
    sys.executable,
    [sys.executable, str(directory / "install.py"), "--workload", "batch", "--answers", answers, *sys.argv[1:]],
)
