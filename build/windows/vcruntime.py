"""Ship the Visual C++ runtime beside a Windows PHP, and prove it is there.

    vcruntime.py copy <x64|arm64> <app-dir>   copy Microsoft's redistributable
                                              CRT and OpenMP DLLs from the
                                              runner's Visual Studio
    vcruntime.py check <app-dir> [<root>]     fail if any DLL or exe under
                                              <root> (default <app-dir>)
                                              imports a VC++ runtime DLL that
                                              is not in <app-dir>

php.net's builds, and everything built with MSVC for them, import
vcruntime140.dll (and vcruntime140_1, msvcp140, vcomp140), which a stock
Windows does not have: without the Visual C++ Redistributable installed,
php.exe exits with 0xC0000135 before it starts. Microsoft allows these DLLs
to be deployed app-locally, beside the exe that loads them, which keeps a pv
install self-contained and needs no admin install.

The check reads import tables rather than running anything, because GitHub's
Windows runners have the redistributable installed: a PHP that would fail on
a clean machine runs fine there.
"""

import glob
import os
import re
import shutil
import struct
import subprocess
import sys

# The VC++ runtime's DLLs: what the redistributable installs and a stock
# Windows lacks. (The UCRT, api-ms-win-crt-*, is part of Windows 10 and later.)
VC_RUNTIME = re.compile(r"^(vcruntime|msvcp|vcomp|concrt|vccorlib)\d+[a-z0-9_]*\.dll$", re.I)


def fail(message: str) -> None:
    raise SystemExit(f"vcruntime: {message}")


def visual_studio() -> str:
    vswhere = os.path.join(
        os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)"),
        "Microsoft Visual Studio", "Installer", "vswhere.exe",
    )
    if not os.path.isfile(vswhere):
        fail(f"no vswhere at {vswhere}: Visual Studio is needed for its redistributable")
    out = subprocess.run(
        [vswhere, "-latest", "-products", "*", "-property", "installationPath"],
        capture_output=True, text=True, check=True,
    ).stdout.strip().splitlines()
    if not out:
        fail("vswhere found no Visual Studio")
    return out[0].strip()


def version_key(path: str) -> tuple:
    return tuple(int(part) for part in re.findall(r"\d+", os.path.basename(path)))


def copy(arch: str, app_dir: str) -> None:
    if arch not in ("x64", "arm64"):
        fail(f"unknown architecture {arch}")
    redist = os.path.join(visual_studio(), "VC", "Redist", "MSVC")
    # Versioned directories only (14.44.35112), newest first; not v143 etc.
    versions = sorted(
        (d for d in glob.glob(os.path.join(redist, "*")) if re.fullmatch(r"[\d.]+", os.path.basename(d))),
        key=version_key, reverse=True,
    )
    for version in versions:
        crt = sorted(glob.glob(os.path.join(version, arch, "Microsoft.VC*.CRT")), key=version_key)
        if crt:
            break
    else:
        fail(f"no {arch} Microsoft.VC*.CRT under {redist}")
    openmp = glob.glob(os.path.join(version, arch, "Microsoft.VC*.OpenMP", "vcomp140.dll"))
    files = sorted(glob.glob(os.path.join(crt[-1], "*.dll"))) + openmp[-1:]
    if not any(os.path.basename(f).lower() == "vcruntime140.dll" for f in files):
        fail(f"{crt[-1]} has no vcruntime140.dll")
    for f in files:
        shutil.copy2(f, app_dir)
    print(f">>> VC++ runtime {os.path.basename(version)} ({arch}): "
          + " ".join(os.path.basename(f) for f in files))


def imports(path: str) -> list[str]:
    """DLL names a PE file imports, normally or delay-loaded."""
    with open(path, "rb") as f:
        data = f.read()
    if data[:2] != b"MZ":
        return []
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        return []
    sections_count, = struct.unpack_from("<H", data, pe + 6)
    optional_size, = struct.unpack_from("<H", data, pe + 20)
    optional = pe + 24
    magic, = struct.unpack_from("<H", data, optional)
    directories = optional + (112 if magic == 0x20B else 96)
    sections = []
    table = optional + optional_size
    for i in range(sections_count):
        virtual_size, virtual_address, raw_size, raw_pointer = struct.unpack_from("<IIII", data, table + 40 * i + 8)
        sections.append((virtual_address, max(virtual_size, raw_size), raw_pointer))

    def offset(rva: int) -> int | None:
        for address, size, pointer in sections:
            if address <= rva < address + size:
                return rva - address + pointer
        return None

    def name_at(rva: int) -> str:
        start = offset(rva)
        if start is None:
            return ""
        return data[start:data.index(b"\0", start)].decode("ascii", "replace")

    names = []
    # (directory index, descriptor size, offset of the name RVA in it)
    for index, size, name_field in ((1, 20, 12), (13, 32, 4)):
        rva, length = struct.unpack_from("<II", data, directories + 8 * index)
        start = offset(rva) if rva else None
        if start is None:
            continue
        while True:
            descriptor = data[start:start + size]
            if len(descriptor) < size or not any(descriptor):
                break
            name_rva, = struct.unpack_from("<I", descriptor, name_field)
            if name_rva:
                names.append(name_at(name_rva))
            start += size
    return [n for n in names if n]


def check(app_dir: str, root: str) -> None:
    present = {name.lower() for name in os.listdir(app_dir)}
    missing: dict[str, list[str]] = {}
    scanned = 0
    for directory, _, files in os.walk(root):
        for name in files:
            if not name.lower().endswith((".dll", ".exe")):
                continue
            path = os.path.join(directory, name)
            scanned += 1
            for dll in imports(path):
                if VC_RUNTIME.match(dll) and dll.lower() not in present:
                    missing.setdefault(dll, []).append(os.path.relpath(path, root))
    if missing:
        for dll, users in sorted(missing.items()):
            print(f"  {dll} (imported by {', '.join(sorted(users)[:5])}"
                  f"{f' and {len(users) - 5} more' if len(users) > 5 else ''})", file=sys.stderr)
        fail(f"{app_dir} lacks VC++ runtime DLLs these files import; "
             "a Windows without the Visual C++ Redistributable could not run them")
    print(f">>> VC++ runtime: every import of the {scanned} DLLs and exes is in {os.path.basename(app_dir)}")


def main() -> None:
    if len(sys.argv) >= 4 and sys.argv[1] == "copy":
        copy(sys.argv[2], sys.argv[3])
    elif len(sys.argv) in (3, 4) and sys.argv[1] == "check":
        check(sys.argv[2], sys.argv[3] if len(sys.argv) == 4 else sys.argv[2])
    else:
        fail(__doc__.split("\n\n")[1])


if __name__ == "__main__":
    main()
