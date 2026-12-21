import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class PortablePackageTests(unittest.TestCase):
    def verify_binary(self, path, limit):
        return subprocess.run(
            ["bash", "-ec", 'source scripts/common.sh; verify_elf_binary "$1"',
             "test", path],
            cwd=ROOT, env=dict(os.environ, MAX_GLIBC_MINOR=str(limit)),
            capture_output=True, text=True, timeout=15,
        )

    def test_glibc_check_uses_version_references(self):
        reference = self.verify_binary("/bin/true", 0)
        self.assertEqual(reference.returncode, 0, reference.stderr)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "program with spaces"
            shutil.copy("/bin/true", path)
            with path.open("ab") as program:
                program.write(b"GLIBC_2.999")
            result = self.verify_binary(path, 998)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, reference.stdout)
        result = self.verify_binary("/bin/true", 1)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("requires GLIBC_2.", result.stderr)

    def test_invalid_binary_and_limit_are_rejected(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "truncated"
            path.write_bytes(b"\x7fELF")
            path.chmod(0o755)
            result = self.verify_binary(path, 28)
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("Traceback", result.stderr)
        result = self.verify_binary("/bin/true", "invalid")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("MAX_GLIBC_MINOR", result.stderr)

    def test_binary_must_have_an_entry_point(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "no-entry"
            subprocess.run(
                ["objcopy", "--set-start", "0", "/bin/true", path], check=True,
            )
            path.chmod(0o755)
            result = self.verify_binary(path, 0)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("entry point", result.stderr)

    def test_tool_cache_rejects_partial_downloads_and_reuses_verified_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "fixture"
            dest = Path(tmp) / "tools" / "tool"
            expected = hashlib.sha256(b"complete").hexdigest()

            def fetch():
                return subprocess.run(
                    ["bash", "-ec", """
                    source scripts/common.sh
                    download() { cp "$1" "$2"; }
                    download_verified "$1" "$2" "$3"
                    """, "test", src, expected, dest],
                    cwd=ROOT, capture_output=True, text=True,
                )

            src.write_bytes(b"partial")
            self.assertNotEqual(fetch().returncode, 0)
            self.assertFalse(dest.exists())
            dest.write_bytes(b"stale")
            src.write_bytes(b"complete")
            self.assertEqual(fetch().returncode, 0)
            self.assertEqual(dest.read_bytes(), src.read_bytes())
            src.unlink()
            self.assertEqual(fetch().returncode, 0)

    def test_installer_preserves_special_characters(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            shutil.copytree(ROOT / "scripts", root / "scripts")
            shutil.copytree(ROOT / "packaging", root / "packaging")
            shutil.copy(ROOT / "VERSION.json", root)
            # Local fixtures keep the test independent of the upstream checkout.
            stage = root / "build/staging"
            icons = stage / "icons/hicolor/256x256/apps"
            icons.mkdir(parents=True)
            (icons / "com.ayugram.desktop.png").touch()
            shutil.copy("/bin/true", stage / "AyuGram")
            env = dict(os.environ, HOME=tmp, OUTPUT_DIR=str(root / "output"),
                       XDG_DATA_HOME=str(root / "data"), VERSION="1.2.3")
            subprocess.run(["bash", "scripts/package-tarball.sh"], cwd=root,
                           env=env, check=True, stdout=subprocess.DEVNULL)
            name = "AyuGram-1.2.3-linux-x86_64"
            subprocess.run(["tar", "-xJf", f"output/{name}.tar.xz"], cwd=root, check=True)
            bundle = root / "AyuGram & Friends | 100%"
            (root / name).rename(bundle)
            subprocess.run([bundle / "install-desktop.sh"], env=env, cwd=root,
                           check=True, stdout=subprocess.DEVNULL)
            entry = root / "data/applications/com.ayugram.desktop.desktop"
            lines = entry.read_text().splitlines()
            exe = str(bundle / "AyuGram")
            self.assertIn(f"TryExec={exe}", lines)
            escaped = exe.replace("%", "%%")
            self.assertIn(f'Exec=env DESKTOPINTEGRATION=1 "{escaped}" -- %U', lines)
            self.assertIn(f'Exec="{escaped}" -quit', lines)
            if shutil.which("desktop-file-validate"):
                subprocess.run(["desktop-file-validate", entry], check=True)


if __name__ == "__main__":
    unittest.main()
