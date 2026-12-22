"""Point and Talk: record the screen while you point and talk, then get a transcript, frames and findings."""
from pathlib import Path

__version__ = "0.1.0"

#: Packaged defaults, registered under the ``afkmode.defaults`` entry point group.
DEFAULTS_FILE = Path(__file__).with_name("defaults.yml")
#: The review skill shipped with the package (a copy of ``skills/point-and-talk-review``).
SKILL_DIR = Path(__file__).with_name("skill")
#: The browser recorder shipped with the package (a copy of ``web``).
WEB_DIR = Path(__file__).with_name("web")
#: The Steam Deck recorder shipped with the package (a copy of ``deck``).
DECK_DIR = Path(__file__).with_name("deck_files")
