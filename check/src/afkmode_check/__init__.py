"""afkmode check runner: snapshots, changed lines, debt and the finding schema."""
from pathlib import Path

__version__ = "0.1.0"

#: Packaged defaults, registered under the ``afkmode.defaults`` entry point group.
DEFAULTS_FILE = Path(__file__).with_name("defaults.yml")
