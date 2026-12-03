#!/usr/bin/env python3
"""Pack a module directory into a flashable Magisk module zip.

    python tools/build-zip.py tab-dp-watchdog
    python tools/build-zip.py v1.4.0-force-sink

The archive root IS the module root (module.prop at the top level, no wrapper
directory), which is what Magisk / KernelSU / APatch / TWRP all expect.
Scripts get 0755, everything else 0644 -- the installer's own set_perm is a
backstop, not the only line of defence.

Output: dist/<module-id>-<version>.zip
"""
import os
import re
import stat
import sys
import zipfile

EXEC_FILES = {
    "service.sh", "screenvid.sh", "wakegate.sh", "otgcut.sh",
    "action.sh", "uninstall.sh", "customize.sh",
    "post-fs-data.sh", "boot-completed.sh",
    "web/autoshut.sh",
    "META-INF/com/google/android/update-binary",
}
EXEC_DIRS = ("web/cgi-bin/",)
SKIP_SUBSTR = (".orig-", ".bak", ".swp")


def mode_for(rel):
    if rel in EXEC_FILES or rel.startswith(EXEC_DIRS):
        return 0o755
    return 0o644


def payload(full):
    """Read a file, forcing text payloads to LF.

    Windows checkouts land here with core.autocrlf=true and the worktree is
    CRLF. Writing those bytes straight into the zip produces scripts whose
    every line ends in \\r -- busybox ash reports "not found" for each command
    and the module silently does nothing on device. Binary assets (png, so,
    arm) must be passed through untouched, so sniff for NUL bytes.
    """
    with open(full, "rb") as fh:
        data = fh.read()
    if b"\0" in data:
        return data
    if b"\r\n" in data:
        print("  normalize CRLF->LF:", os.path.basename(full))
    return data.replace(b"\r\n", b"\n")


def read_prop(path, key):
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            if line.startswith(key + "="):
                return line.split("=", 1)[1].strip()
    return None


def main(argv):
    if len(argv) != 2:
        print(__doc__)
        return 2
    src = os.path.abspath(argv[1])
    prop = os.path.join(src, "module.prop")
    if not os.path.isfile(prop):
        print("not a module dir (no module.prop): %s" % src)
        return 2

    mod_id = read_prop(prop, "id") or os.path.basename(src)
    version = read_prop(prop, "version") or "0"
    version = re.sub(r"[^0-9A-Za-z._-]", "-", version).strip("-")

    out_dir = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "dist")
    os.makedirs(out_dir, exist_ok=True)
    out = os.path.join(out_dir, "%s-%s.zip" % (mod_id, version))
    if os.path.exists(out):
        os.remove(out)

    entries = []
    for root, dirs, files in os.walk(src):
        dirs.sort()
        for f in sorted(files):
            full = os.path.join(root, f)
            rel = os.path.relpath(full, src).replace(os.sep, "/")
            if any(s in rel for s in SKIP_SUBSTR):
                print("skip (backup):", rel)
                continue
            entries.append((rel, full))

    # module.prop first: some flash tools peek at the first entry
    entries.sort(key=lambda e: (e[0] != "module.prop", e[0]))

    with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as z:
        for rel, full in entries:
            zi = zipfile.ZipInfo(rel)
            zi.date_time = (2026, 12, 3, 0, 0, 0)
            m = mode_for(rel)
            zi.external_attr = (stat.S_IFREG | m) << 16
            zi.compress_type = zipfile.ZIP_DEFLATED
            body = payload(full)
            z.writestr(zi, body)
            printed = os.path.getsize(full)
            if len(body) != printed:
                print("%04o %7d  %s  (LF, was %d)" % (m, len(body), rel, printed))
            else:
                print("%04o %7d  %s" % (m, printed, rel))

    with zipfile.ZipFile(out) as z:
        dirty = [n for n in z.namelist() if b"\r" in z.read(n) and b"\0" not in z.read(n)]
    if dirty:
        print("\nERROR: CR bytes survived in: %s" % ", ".join(dirty))
        return 1

    print("\nbuilt: %s (%d bytes, %d files)" % (out, os.path.getsize(out), len(entries)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
