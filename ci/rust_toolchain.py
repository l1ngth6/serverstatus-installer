"""Choose one exact Rust toolchain for both native runners (Python 3.11+)."""
import re
import sys
import tomllib
from pathlib import Path
from urllib.request import urlopen


def minimum_version(root):
    workspace = tomllib.loads((root / "Cargo.toml").read_text())["workspace"]
    minimum = (1, 97, 0)  # Keep the previously tested floor for older upstream refs.
    for member in ("server", "client", "common"):
        path = root / member / "Cargo.toml"
        package = tomllib.loads(path.read_text())["package"]
        version = package.get("rust-version")
        if version is None:
            continue
        if version == {"workspace": True}:
            version = workspace.get("package", {}).get("rust-version")
        if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?", version):
            raise ValueError(f"Invalid or unresolved rust-version in {path}")
        if version.count(".") == 1:
            version += ".0"
        minimum = max(minimum, tuple(map(int, version.split("."))))
    return minimum


def select_version(minimum, manifest):
    version = manifest["pkg"]["rustc"]["version"].split()[0]
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Invalid rustc version in Rust channel manifest")
    actual = tuple(map(int, version.split(".")))
    if actual[:2] != minimum[:2] or actual < minimum:
        raise ValueError(f"Rust channel offers {version}, expected {minimum} or newer in that series")
    return version


if __name__ == "__main__":
    required = minimum_version(Path(sys.argv[1]))
    channel = f"{required[0]}.{required[1]}"
    print(f"Minimum Rust version: {'.'.join(map(str, required))}", file=sys.stderr)
    with urlopen(f"https://static.rust-lang.org/dist/channel-rust-{channel}.toml", timeout=30) as response:
        print(select_version(required, tomllib.load(response)))
