"""Content hash of the fixture server's code: server.py plus every file under pages/ (and the case list).
serve.zsh --start records it when it starts a server and compares it on the next --start, so a server started
from older code is restarted (ofs-5jq).

    python3 -I harness/fixtures/code_stamp.py          print the hash of the files on disk
    python3 -I harness/fixtures/code_stamp.py --stale <recorded-file>   exit 0 when the recorded hash differs or is missing
"""

import hashlib
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
CODE = ("server.py", "cases.json", "creds.json")


def code_files(root=HERE):
    root = Path(root)
    files = [root / name for name in CODE if (root / name).is_file()]
    pages = root / "pages"
    if pages.is_dir():
        files += sorted(p for p in pages.rglob("*") if p.is_file())
    return files


def code_hash(root=HERE):
    root = Path(root)
    digest = hashlib.sha256()
    for path in code_files(root):
        digest.update(str(path.relative_to(root)).encode() + b"\0")
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def is_stale(recorded_path, root=HERE):
    """True when nothing was recorded or the recorded hash is not the hash of the files now."""
    try:
        recorded = Path(recorded_path).read_text().strip()
    except OSError:
        return True
    return recorded != code_hash(root)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "--stale":
        sys.exit(0 if is_stale(sys.argv[2]) else 1)
    print(code_hash())
