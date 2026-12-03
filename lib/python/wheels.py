"""Builds the Python packages' wheels into dist/, at the version in
version.txt: one for each platform that `zig build python` built a library for
in <package>/libs/, and one for anywhere else, without a library, where every
function raises Error with code "OperationUnsupported".

A wheel is a zip of the package and its metadata, so this needs no build tools.
It sets every file's date, so the same files give the same wheels.

Usage: python3 wheels.py
"""

import base64
import hashlib
import os
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPOSITORY = "https://github.com/sprisa/clonetree"
PACKAGES = {
    "clonefile": "Copy-on-write clones of files and directories, on macOS (APFS) and on Linux filesystems with reflinks (XFS, Btrfs)",
    "clonetree": "Copy-on-write snapshots of a project directory, as the clonetree CLI makes them, on macOS (APFS) and Linux (XFS, Btrfs)",
}


def metadata(name: str, version: str, summary: str, readme: str) -> str:
    return "".join(
        f"{line}\n"
        for line in [
            "Metadata-Version: 2.4",
            f"Name: {name}",
            f"Version: {version}",
            f"Summary: {summary}",
            "Author-email: Gabriel Meola <banter@gabe.mx>",
            "License-Expression: MPL-2.0",
            "Keywords: apfs,btrfs,clone,copy-on-write,reflink,snapshot,xfs",
            f"Project-URL: Homepage, {REPOSITORY}/tree/main/lib/python/{name}",
            f"Project-URL: Source, {REPOSITORY}",
            f"Project-URL: Issues, {REPOSITORY}/issues",
            "Classifier: Operating System :: MacOS",
            "Classifier: Operating System :: POSIX :: Linux",
            "Classifier: Programming Language :: Python :: 3",
            "Classifier: Topic :: System :: Filesystems",
            "Classifier: Typing :: Typed",
            "Requires-Python: >=3.11",
            "Description-Content-Type: text/markdown",
        ]
    ) + f"\n{readme}"


def wheel(name: str, version: str, tag: str, library: str | None) -> str:
    package_dir = os.path.join(HERE, name, name)
    files: dict[str, bytes] = {}
    for file in sorted(os.listdir(package_dir)):
        if file.endswith(".py") or file == "py.typed":
            with open(os.path.join(package_dir, file), "rb") as f:
                files[f"{name}/{file}"] = f.read()
    if library:
        with open(library, "rb") as f:
            files[f"{name}/{os.path.basename(library)}"] = f.read()
    dist_info = f"{name}-{version}.dist-info"
    with open(os.path.join(HERE, name, "README.md")) as f:
        files[f"{dist_info}/METADATA"] = metadata(name, version, PACKAGES[name], f.read()).encode()
    files[f"{dist_info}/WHEEL"] = (
        "Wheel-Version: 1.0\n"
        "Generator: clonetree wheels.py\n"
        f"Root-Is-Purelib: {'false' if library else 'true'}\n"
        f"Tag: py3-none-{tag}\n"
    ).encode()
    record = "".join(f"{path},sha256={digest(data)},{len(data)}\n" for path, data in files.items())
    files[f"{dist_info}/RECORD"] = (record + f"{dist_info}/RECORD,,\n").encode()

    path = os.path.join(HERE, "dist", f"{name}-{version}-py3-none-{tag}.whl")
    with zipfile.ZipFile(path, "w") as whl:
        for file, data in files.items():
            info = zipfile.ZipInfo(file, date_time=(1980, 1, 1, 0, 0, 0))
            info.external_attr = (0o755 if file.endswith((".so", ".dylib")) else 0o644) << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            whl.writestr(info, data)
    return path


def digest(data: bytes) -> str:
    return base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode()


def main() -> None:
    with open(os.path.join(HERE, "..", "..", "version.txt")) as f:
        version = f.read().strip()
    os.makedirs(os.path.join(HERE, "dist"), exist_ok=True)
    for name in PACKAGES:
        libs = os.path.join(HERE, name, "libs")
        tags = sorted(os.listdir(libs)) if os.path.isdir(libs) else []
        if not tags:
            raise SystemExit(f"{libs} has no libraries. Run: zig build python, in lib/")
        for tag in tags:
            (library,) = os.listdir(os.path.join(libs, tag))
            print(wheel(name, version, tag, os.path.join(libs, tag, library)))
        print(wheel(name, version, "any", None))


if __name__ == "__main__":
    main()
