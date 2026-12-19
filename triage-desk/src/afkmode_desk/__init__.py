"""Triage Desk: decide a set of items one at a time on a local page, with their frames and recording."""
from pathlib import Path

__version__ = "0.1.0"

#: Packaged defaults, registered under the ``afkmode.defaults`` entry point group.
DEFAULTS_FILE = Path(__file__).with_name("defaults.yml")
#: The skill shipped with the package (a copy of ``skills/triage-desk``).
SKILL_DIR = Path(__file__).with_name("skill")
#: The contract, shipped with the package (a copy of ``docs/contract.md``).
CONTRACT_FILE = Path(__file__).with_name("docs") / "contract.md"
