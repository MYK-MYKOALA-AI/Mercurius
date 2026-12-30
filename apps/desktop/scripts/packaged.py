"""Install from an extracted release after checking its published archive SHA-256."""
from pathlib import Path
import sys

sys.dont_write_bytecode = True

from deployment import run, stage_package


if __name__ == "__main__":
    run(lambda output, system: stage_package(Path(__file__).resolve().parent, output, system))
