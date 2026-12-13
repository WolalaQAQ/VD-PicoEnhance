"""Verify one packaged client profile, including the nested capability client."""
import argparse
import io
from pathlib import Path
import zipfile


CLIENTS = ("VirtualDesktop.Android", "VirtualDesktop11345.Android", "VirtualDesktop11345.PicoFix")


def verify_client(directory, expected):
    def check(name, content):
        found = [package for package in CLIENTS if package.encode() in content]
        if found != [expected]:
            raise ValueError(f"{name}: expected only {expected}, found {found}")

    with zipfile.ZipFile(directory / "vdhs_zygisk.zip") as module:
        for name in (
            "zygisk/arm64-v8a.so", "capability/classes.dex",
            "bin/vdhs-mixedvrd", "service.sh", "customize.sh",
        ):
            check(name, module.read(name))
        # Clang can fold the Shell's string comparison into instructions.
        if not module.read("payload/libvdhs_shell.so").startswith(b"\x7fELF"):
            raise ValueError("invalid Shell library")
        with zipfile.ZipFile(io.BytesIO(module.read("capability/control.jar"))) as jar:
            check("control.jar", jar.read("classes.dex"))
        if module.read("payload/hand_mesh_fb.bin") != (directory / "hand_mesh_fb.bin").read_bytes():
            raise ValueError("bundled mesh differs from the installer's copy")
        if expected != CLIENTS[0]:
            check("module.prop", module.read("module.prop"))
    check("installer", (directory / "install-vd-picoenhance.ps1").read_bytes())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("package", choices=CLIENTS)
    args = parser.parse_args()
    verify_client(args.directory, args.package)
    print(f"Verified {args.package}")
