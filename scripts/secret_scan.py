#!/usr/bin/env python3
"""High-signal secret, credential-file, and hidden-unicode scan.

Default: every file git could commit (tracked + untracked-not-ignored).
--staged: the staged content of added/changed files (what the commit will hold).
Adapted from SisuPrEditor scripts/secret_scan.py. Exit 1 on any finding.
"""
import fnmatch
import os
import re
import subprocess
import sys

SECRETS = [
    re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----"),
    re.compile(r"AKIA[0-9A-Z]{16}"),
    re.compile(r"gh[pousr]_[A-Za-z0-9]{30,}"),
    re.compile(r"github_pat_[A-Za-z0-9_]{40,}"),
    re.compile(r"xox[baprs]-[A-Za-z0-9-]{10,}"),
    re.compile(r"sk-(?:proj-|ant-)?[A-Za-z0-9_-]{32,}"),
    re.compile(r"AIza[0-9A-Za-z_-]{35}"),
]
# Credential files by name: adb keys, signing material, env files, sync tokens.
CREDENTIAL_FILES = [
    ".env", "*.env", ".sync_token", "adbkey", "*.p12", "*.p8", "*.pfx",
    "*.mobileprovision", "*.provisionprofile", "*.keystore", "*.jks", "key.properties",
]
# Trojan-source controls and invisible marks. Not U+200C/U+200D: emoji and scripts need joiners.
HIDDEN = [0x200b, 0x200e, 0x200f, 0x202a, 0x202b, 0x202c, 0x202d, 0x202e,
          0x2066, 0x2067, 0x2068, 0x2069]
MAX_BYTES = 2_000_000


def git(*args):
    return subprocess.run(["git", *args], capture_output=True, check=True).stdout


def candidates(staged):
    if staged:
        names = git("diff", "--cached", "--name-only", "--diff-filter=ACMR", "-z")
    else:
        names = git("ls-files", "-co", "--exclude-standard", "-z")
    return [n for n in names.decode("utf-8", "surrogateescape").split("\0") if n]


def content(rel, staged):
    if staged:
        data = git("show", f":{rel}")
    else:
        if not os.path.isfile(rel) or os.path.islink(rel):
            return None
        if os.path.getsize(rel) > MAX_BYTES:
            return None
        with open(rel, "rb") as f:
            data = f.read()
    if len(data) > MAX_BYTES or b"\0" in data[:8192]:
        return None
    return data.decode("utf-8", errors="ignore")


def main():
    staged = "--staged" in sys.argv[1:]
    os.chdir(git("rev-parse", "--show-toplevel").decode().strip())
    findings = []
    for rel in candidates(staged):
        base = os.path.basename(rel)
        if any(fnmatch.fnmatch(base, pat) for pat in CREDENTIAL_FILES):
            findings.append(f"CREDENTIAL-FILE {rel}")
            continue
        text = content(rel, staged)
        if text is None:
            continue
        for rx in SECRETS:
            if rx.search(text):
                findings.append(f"SECRET {rel} ({rx.pattern})")
                break
        for ch in HIDDEN:
            if chr(ch) in text:
                findings.append(f"HIDDEN-UNICODE {rel} (U+{ch:04X})")
                break
    for line in findings:
        print(line)
    print(f"secret_scan: failures={len(findings)} ({'staged' if staged else 'tree'})")
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
