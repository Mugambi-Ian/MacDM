#!/usr/bin/env python3
"""Surveys the real RAR archives of Tests/Fixtures/rar and prints the table frozen in RealRarTable.swift.

Every archive is listed with 7-Zip and unpacked with bsdtar, both under sandbox-exec with no network
and no right to write outside a new temporary folder. A file counts as correct only when its size
and CRC32 (or BLAKE2sp) are those in the archive's own headers, as 7-Zip lists them.

    rartable.py survey [--rar-7zz PATH]   one line per archive: what each tool made of it
    rartable.py swift                     the rows for the test, valid archives only
"""
import argparse
import hashlib
import os
import re
import shutil
import stat
import subprocess
import tempfile
import time
import unicodedata
import zlib

FIXTURES = os.path.join(os.path.dirname(os.path.abspath(__file__)), "../../Packages/MacDMCore/Tests/Fixtures/rar")
SEVEN = "/opt/homebrew/bin/7zz"
BSDTAR = "/usr/bin/bsdtar"
LIMIT = 40
ENV = {"PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8", "TZ": "UTC"}


def confined(arguments, folder, files=(), limit=LIMIT):
    """(status, output); status None when it had to be killed. `files` go to standard input in order."""
    profile = ('(version 1)(allow default)(deny network*)(deny file-write*)'
               '(allow file-write* (literal "/dev/null") (subpath (param "OUT")))')
    data = b"".join(open(f, "rb").read() for f in files)
    command = ["/usr/bin/sandbox-exec", "-D", "OUT=" + os.path.realpath(folder), "-p", profile] + arguments
    try:
        done = subprocess.run(command, input=data, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              cwd=folder, env=ENV, timeout=limit)
        return done.returncode, done.stdout.decode("utf-8", "replace")
    except subprocess.TimeoutExpired:
        return None, "killed after %d s" % limit


def volumes(name):
    match = re.fullmatch(r"(.+\.part)(\d+)\.rar", name)
    if not match:
        return [name]
    found = [n for n in os.listdir(FIXTURES) if re.fullmatch(re.escape(match[1]) + r"\d+\.rar", n)]
    return sorted(found, key=lambda n: int(re.search(r"(\d+)\.rar$", n)[1]))


def listing(name, folder):
    status, text = confined([SEVEN, "l", "-slt", "-sccUTF-8", "-spd", "--", os.path.join(FIXTURES, name)], folder)
    entries = []
    for line in text.partition("----------")[2].splitlines():
        key, separator, value = line.partition(" =")
        if separator and key == "Path":
            entries.append({})
        if separator and entries:
            entries[-1].setdefault(key, value.strip(" ") if key != "Path" else value[1:])
    return status, entries, text


def digest(path):
    crc, sha, size = 0, hashlib.sha256(), 0
    with open(path, "rb") as file:
        while block := file.read(1 << 20):
            crc, size = zlib.crc32(block, crc), size + len(block)
            sha.update(block)
    return size, "%08X" % crc, sha.hexdigest()


def tree(root):
    """relative name (NFC) -> (kind, detail)"""
    found = {}
    for folder, folders, files in os.walk(root, onerror=lambda e: None):
        for item in folders + files:
            path = os.path.join(folder, item)
            info = os.lstat(path)
            key = unicodedata.normalize("NFC", os.path.relpath(path, root))
            if stat.S_ISLNK(info.st_mode):
                found[key] = ("link", os.readlink(path))
            elif stat.S_ISDIR(info.st_mode):
                os.chmod(path, 0o700)
                found[key] = ("folder", "")
            elif stat.S_ISREG(info.st_mode):
                mode = stat.S_IMODE(info.st_mode)
                os.chmod(path, 0o600)
                found[key] = ("file", digest(path) + (mode, info.st_nlink, info.st_mtime_ns))
            else:
                found[key] = ("special", "")
    return found


def judge(entries, found, root):
    """What is wrong with `found`, compared with the archive's own headers."""
    problems, notes, seen = [], [], set()
    by_name = {unicodedata.normalize("NFC", e["Path"]): e for e in entries}
    for name, entry in by_name.items():
        seen.add(name)
        kind, detail = found.get(name, (None, None))
        is_link = entry.get("Symbolic Link") or re.search(r"\bl[rwx-]{9}\b", entry.get("Attributes", ""))
        if entry.get("Folder") == "+":
            if kind != "folder":
                problems.append("folder %s is %s" % (name, kind))
            continue
        if is_link:
            if kind != "link":
                problems.append("link %s is %s" % (name, kind))
            continue
        if kind != "file":
            problems.append("%s is %s" % (name, kind or "missing"))
            continue
        origin = by_name.get(entry.get("Hard Link") or entry.get("Copy Link") or name, entry)
        if detail[0] != int(entry["Size"] or 0):
            problems.append("%s has size %d, not %s" % (name, detail[0], entry["Size"]))
        elif origin.get("CRC"):
            if detail[1] != origin["CRC"]:
                problems.append("%s has CRC %s, not %s" % (name, detail[1], origin["CRC"]))
        elif origin.get("Checksum"):
            text = confined([SEVEN, "h", "-scrcBLAKE2sp", "--", os.path.join(root, name)], root)[1]
            if origin["Checksum"] not in text:
                problems.append("%s has another BLAKE2sp" % name)
            else:
                notes.append("BLAKE2sp")
        elif int(entry["Size"] or 0):
            problems.append("%s has no checksum to compare" % name)
        listed = entry.get("Modified", "")[:19]
        if listed and time.strftime("%Y-%m-%d %H:%M:%S", time.gmtime(detail[5] // 10**9)) != listed:
            problems.append("%s has date %d, not %s" % (name, detail[5] // 10**9, listed))
        if detail[3] & 0o600 != 0o600:
            notes.append("%s mode %03o" % (name, detail[3]))
    for name in found:
        if name not in seen and not any(s.startswith(name + "/") for s in seen):
            problems.append("%s is not in the listing" % name)
    return problems, notes


def attempt(tool, name, parts, entries):
    root = tempfile.mkdtemp(prefix="rartable.")
    try:
        paths = [os.path.join(FIXTURES, part) for part in parts]
        if tool == BSDTAR:
            status, text = confined([BSDTAR, "-x", "-f", "-", "--no-same-owner", "--no-same-permissions", "--no-acls",
                                     "--no-xattrs", "--no-fflags"], root, paths)
        else:
            status, text = confined([tool, "x", "-y", "-aou", "-snl-", "-spd", "-sccUTF-8", "-ppassword", "-o.", "--",
                                     paths[0]], root)
        found = tree(root)
        problems, notes = judge(entries, found, root)
        return status, text, problems, notes, found
    finally:
        shutil.rmtree(root, ignore_errors=True)


def archives():
    for name in sorted(os.listdir(FIXTURES)):
        match = re.search(r"\.part(\d+)\.rar$", name)
        if name.startswith("rar") and (not match or int(match[1]) == 1):
            yield name


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("what", choices=["survey", "swift"])
    parser.add_argument("--rar-7zz")
    parser.add_argument("names", nargs="*")
    options = parser.parse_args()
    for name in options.names or archives():
        parts = volumes(name)
        with tempfile.TemporaryDirectory(prefix="rartable.") as folder:
            status, entries, text = listing(name, folder)
        encrypted = "Encrypted = +" in text or "Enter password" in text
        tools = [BSDTAR] + ([SEVEN] + ([options.rar_7zz] if options.rar_7zz else []) if options.what == "survey" else [])
        if options.what == "survey":
            methods = sorted({e.get("Method", "") for e in entries})
            print("%s  list=%s entries=%d%s %s" % (name, status, len(entries), " encrypted" if encrypted else "", methods))
        for tool in tools:
            result, said, problems, notes, found = attempt(tool, name, parts, entries)
            if options.what == "survey":
                verdict = "CORRECT" if not problems and entries and status == 0 else "WRONG"
                first = [l for l in said.splitlines() if "rror" in l or "bsdtar" in l][:2]
                print("    %-8s exit=%s %s %s %s %s" % ("rar-7zz" if tool == options.rar_7zz else os.path.basename(tool), result, verdict, problems[:3], notes, first))
            elif not name.endswith(".exe") and status == 0 and entries and not problems and not encrypted and not name.endswith(".exe"):
                print('    RealRar("%s", [' % name)
                for path in sorted(found):
                    kind, detail = found[path]
                    if kind == "file":
                        print('        .file("%s", %d, "%s"),' % (path, detail[0], detail[2]))
                    else:
                        print('        .%s("%s"%s),' % (kind, path, ', "%s"' % detail if kind == "link" else ""))
                print("    ]),")


if __name__ == "__main__":
    main()
