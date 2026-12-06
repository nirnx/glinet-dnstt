#!/usr/bin/env python3
"""Build opkg packages and feed indexes, with no OpenWrt SDK and no GNU tar.

    ipk.py pack <pkgdir> <outdir> [--arch ARCH]
        -> <outdir>/<Package>_<Version>_<Architecture>.ipk

    ipk.py index <feeddir>
        -> <feeddir>/Packages and Packages.gz, covering every *.ipk in it

A package directory holds:

    control      the opkg control stanza; @ARCH@ and @INSTALLED_SIZE@ are
                 filled in here
    preinst, postinst, prerm, postrm, conffiles    (all optional)
    data/        the files to install, laid out as they sit under /

An .ipk as OpenWrt's opkg reads it is a gzipped tar of three members:
./debian-binary, ./data.tar.gz and ./control.tar.gz. Every archive is written
with fixed owner, order and (given SOURCE_DATE_EPOCH) timestamps, so rebuilding
the same input on the same machine gives the same bytes.
"""
import argparse
import gzip
import hashlib
import io
import os
import sys
import tarfile
import time

SCRIPTS = ("preinst", "postinst", "prerm", "postrm")
MTIME = int(os.environ.get("SOURCE_DATE_EPOCH") or time.time())


def tar_gz(members):
    """Gzipped tar of (name, mode, bytes-or-None) entries; None marks a directory."""
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.GNU_FORMAT) as tar:
        for name, mode, content in members:
            info = tarfile.TarInfo(name)
            info.mode = mode
            info.mtime = MTIME
            info.uid = info.gid = 0
            info.uname = info.gname = "root"
            if content is None:
                info.type = tarfile.DIRTYPE
                tar.addfile(info)
            else:
                info.size = len(content)
                tar.addfile(info, io.BytesIO(content))
    out = io.BytesIO()
    with gzip.GzipFile(fileobj=out, mode="wb", mtime=0, filename="") as gz:
        gz.write(raw.getvalue())
    return out.getvalue()


def read_file(path):
    with open(path, "rb") as f:
        return f.read()


def data_members(data_dir):
    """The data/ tree as tar members. Git keeps only the executable bit, so
    modes are normalised to 755 for directories and executables, 644 otherwise."""
    members = [("./", 0o755, None)]
    installed_size = 0
    for root, dirs, files in os.walk(data_dir):
        dirs.sort()
        rel = os.path.relpath(root, data_dir)
        prefix = "./" if rel == "." else "./" + rel.replace(os.sep, "/") + "/"
        for name in dirs:
            members.append((prefix + name + "/", 0o755, None))
        for name in sorted(files):
            path = os.path.join(root, name)
            if os.path.islink(path) or not os.path.isfile(path):
                sys.exit(f"{path}: only regular files and directories are supported")
            content = read_file(path)
            installed_size += len(content)
            members.append((prefix + name, 0o755 if os.access(path, os.X_OK) else 0o644, content))
    # tar wants a directory before its contents; a plain sort on the name does that
    members.sort(key=lambda m: m[0])
    return members, installed_size


def control_fields(text):
    fields = {}
    for line in text.splitlines():
        if line and not line[0].isspace() and ":" in line:
            key, value = line.split(":", 1)
            fields[key.strip()] = value.strip()
    return fields


def pack(pkgdir, outdir, arch):
    members, installed_size = data_members(os.path.join(pkgdir, "data"))

    control = read_file(os.path.join(pkgdir, "control")).decode()
    if "@ARCH@" in control:
        if not arch:
            sys.exit(f"{pkgdir}: control uses @ARCH@, so --arch is required")
        control = control.replace("@ARCH@", arch)
    control = control.replace("@INSTALLED_SIZE@", str(installed_size))
    fields = control_fields(control)

    control_members = [("./", 0o755, None), ("./control", 0o644, control.encode())]
    for script in SCRIPTS:
        path = os.path.join(pkgdir, script)
        if os.path.isfile(path):
            control_members.append(("./" + script, 0o755, read_file(path)))
    conffiles = os.path.join(pkgdir, "conffiles")
    if os.path.isfile(conffiles):
        control_members.append(("./conffiles", 0o644, read_file(conffiles)))

    ipk = tar_gz([
        ("./debian-binary", 0o644, b"2.0\n"),
        ("./data.tar.gz", 0o644, tar_gz(members)),
        ("./control.tar.gz", 0o644, tar_gz(control_members)),
    ])

    os.makedirs(outdir, exist_ok=True)
    # an epoch ("1:2.0-1") is part of the version but not of the file name
    version = fields["Version"].split(":", 1)[-1]
    out = os.path.join(outdir, f"{fields['Package']}_{version}_{fields['Architecture']}.ipk")
    with open(out, "wb") as f:
        f.write(ipk)
    print(f"packed {out} ({len(ipk)} bytes)")


def ipk_control(ipk_bytes):
    with tarfile.open(fileobj=io.BytesIO(ipk_bytes), mode="r:gz") as outer:
        control_tar = outer.extractfile("./control.tar.gz").read()
    with tarfile.open(fileobj=io.BytesIO(control_tar), mode="r:gz") as inner:
        return inner.extractfile("./control").read().decode()


def index(feeddir):
    stanzas = []
    names = sorted(n for n in os.listdir(feeddir) if n.endswith(".ipk"))
    for name in names:
        ipk = read_file(os.path.join(feeddir, name))
        stanza = ipk_control(ipk).strip("\n")
        stanza += f"\nFilename: {name}\nSize: {len(ipk)}\nSHA256sum: {hashlib.sha256(ipk).hexdigest()}\n"
        stanzas.append(stanza)
    text = "\n".join(stanzas).encode()
    with open(os.path.join(feeddir, "Packages"), "wb") as f:
        f.write(text)
    with open(os.path.join(feeddir, "Packages.gz"), "wb") as f:
        with gzip.GzipFile(fileobj=f, mode="wb", mtime=0, filename="") as gz:
            gz.write(text)
    print(f"indexed {feeddir}: {len(names)} package(s)")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("pack")
    p.add_argument("pkgdir")
    p.add_argument("outdir")
    p.add_argument("--arch")
    p = sub.add_parser("index")
    p.add_argument("feeddir")
    args = parser.parse_args()
    if args.command == "pack":
        pack(args.pkgdir, args.outdir, args.arch)
    else:
        index(args.feeddir)


if __name__ == "__main__":
    main()
