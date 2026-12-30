"""Install from a trusted Mercurius source snapshot."""
from deployment import run
from release import build

if __name__ == "__main__":
    run(build)
