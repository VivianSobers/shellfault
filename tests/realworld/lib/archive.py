"""Builds a fixture payload archive with fixed dates and owners, so the same tree always gives the same bytes.

Usage: python3 -I archive.py SRC_DIR OUT.tar.gz|OUT.zip
Entries are the files under SRC_DIR, relative to it, in sorted order, keeping the executable bit.
"""
import gzip
import io
import os
import sys
import tarfile
import zipfile


def entries(src):
    out = []
    for root, dirs, files in os.walk(src):
        dirs.sort()
        for name in sorted(files):
            path = os.path.join(root, name)
            out.append((os.path.relpath(path, src), path))
    return out


def build_tar(src, dest):
    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        for rel, path in entries(src):
            info = tar.gettarinfo(path, rel)
            info.mtime = 0
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.mode = 0o755 if os.access(path, os.X_OK) else 0o644
            with open(path, "rb") as f:
                tar.addfile(info, f)
    with open(dest, "wb") as f:
        with gzip.GzipFile(filename="", mode="wb", fileobj=f, mtime=0) as gz:
            gz.write(raw.getvalue())


def build_zip(src, dest):
    with zipfile.ZipFile(dest, "w", zipfile.ZIP_DEFLATED) as z:
        for rel, path in entries(src):
            info = zipfile.ZipInfo(rel, date_time=(1980, 1, 1, 0, 0, 0))
            mode = 0o755 if os.access(path, os.X_OK) else 0o644
            info.external_attr = (0o100000 | mode) << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            with open(path, "rb") as f:
                z.writestr(info, f.read())


def main():
    src, dest = sys.argv[1], sys.argv[2]
    if dest.endswith(".zip"):
        build_zip(src, dest)
    else:
        build_tar(src, dest)


if __name__ == "__main__":
    main()
