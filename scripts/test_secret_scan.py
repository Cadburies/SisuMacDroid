#!/usr/bin/env python3
"""Tests for scripts/secret_scan.py: run it against throwaway git repos."""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

SCANNER = os.path.join(os.path.dirname(os.path.abspath(__file__)), "secret_scan.py")
FAKE_KEY = "-----BEGIN " + "OPENSSH PRIVATE KEY-----\nAAAA\n"
FAKE_GH = "token = gh" + "p_" + "A" * 36 + "\n"


class SecretScanTest(unittest.TestCase):
    def setUp(self):
        self.repo = tempfile.mkdtemp(prefix="secret-scan-")
        self.git("init", "-q")

    def tearDown(self):
        shutil.rmtree(self.repo)

    def git(self, *args):
        subprocess.run(["git", *args], cwd=self.repo, check=True, capture_output=True)

    def write(self, rel, text):
        path = os.path.join(self.repo, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)

    def scan(self, *args):
        return subprocess.run([sys.executable, SCANNER, *args], cwd=self.repo,
                              capture_output=True, text=True)

    def assert_flags(self, rel, text, kind, *args):
        self.write(rel, text)
        if "--staged" in args:
            self.git("add", rel)
        r = self.scan(*args)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn(kind, r.stdout)
        self.assertIn(rel, r.stdout)

    def test_clean_tree_passes(self):
        self.write("README.md", "# Project\nNo secrets here.\n")
        self.write("emoji.txt", "family \U0001F468\u200d\U0001F469\u200d\U0001F467\n")
        self.write(".env.example", "API_KEY=\n")
        r = self.scan()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("failures=0", r.stdout)

    def test_private_key_in_tree(self):
        self.assert_flags("notes/key.txt", FAKE_KEY, "SECRET")

    def test_token_in_staged_content(self):
        self.assert_flags("config.yml", FAKE_GH, "SECRET", "--staged")

    def test_credential_file_name(self):
        self.assert_flags("secrets.env", "X=1\n", "CREDENTIAL-FILE")

    def test_adb_key_file_name_staged(self):
        self.assert_flags("keys/adbkey", "anything\n", "CREDENTIAL-FILE", "--staged")

    def test_hidden_bidi_control(self):
        self.assert_flags("src/a.swift", "let a = 1 // \u202e reversed\n", "HIDDEN-UNICODE")

    def test_staged_mode_ignores_unstaged_secret(self):
        self.write("clean.txt", "ok\n")
        self.git("add", "clean.txt")
        self.write("later.txt", FAKE_KEY)
        r = self.scan("--staged")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_staged_mode_reads_index_not_worktree(self):
        self.write("a.txt", FAKE_KEY)
        self.git("add", "a.txt")
        self.write("a.txt", "cleaned after staging\n")
        r = self.scan("--staged")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
