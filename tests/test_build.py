"""Exercise the real build script with a local gitlink and a simulated Docker CLI."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class BuildTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for folder in ("scripts", "packaging"):
            shutil.copytree(ROOT / folder, self.root / folder)
        shutil.copy(ROOT / "Makefile", self.root)
        self.env = dict(
            HOME=tmp.name, PATH=tmp.name + os.pathsep + os.environ["PATH"], PYTHONPATH=tmp.name,
            AUTO_BUILD_DOCKER_IMAGE="1", STRIP="0", MAX_GLIBC_MINOR="0",
            CONTAINER_RUNNER="docker", APPIMAGETOOL=str(self.root / "appimagetool"),
            GIT_CONFIG_GLOBAL=os.devnull, GIT_TERMINAL_PROMPT="0", GIT_ALLOW_PROTOCOL="file",
        )
        module = self.root / "upstream/AyuGramDesktop"
        art = module / "Telegram/Resources/art"
        art.mkdir(parents=True)
        (art / "icon256.png").touch()
        (module / "Telegram/CMakeLists.txt").touch()
        docker_dir = module / "Telegram/build/docker/centos_env"
        docker_dir.mkdir(parents=True)
        (docker_dir / "gen_dockerfile.py").write_text("print('FROM scratch')\n")
        (self.root / "jinja2.py").touch()

        def git(cwd, *args):
            return subprocess.check_output(
                ["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", *args],
                cwd=cwd, env=self.env, text=True,
            ).strip()

        git(module, "init", "-q")
        git(module, "add", ".")
        git(module, "commit", "-qm", "test fixture")
        sha = git(module, "rev-parse", "HEAD")
        git(self.root, "init", "-q")
        (self.root / ".gitmodules").write_text(
            '[submodule "upstream/AyuGramDesktop"]\n'
            f'path = upstream/AyuGramDesktop\nurl = {module}\n'
        )
        git(self.root, "update-index", "--add", "--cacheinfo", f"160000,{sha},upstream/AyuGramDesktop")
        data = json.loads((ROOT / "VERSION.json").read_text())
        data["upstream_commit"] = sha
        (self.root / "VERSION.json").write_text(json.dumps(data))
        self.git = git
        self.install_mock_tools()

    def install_mock_tools(self):
        (self.root / "appimagetool").write_text('#!/bin/sh\nprintf test > "$3"\n')
        (self.root / "docker").write_text("""#!/bin/bash
set -eu
echo "$1" >> "$HOME/docker.log"
out="$HOME/upstream/AyuGramDesktop/out"
case "$1" in
  info) exit 0 ;;
  pull) [[ "$FAIL" != pull ]] ;;
  build) grep -q 'FROM scratch'; touch "$HOME/local-image" ;;
  run)
    if [[ "$*" == *"ccache -s"* ]]; then exit 0; fi
    if [[ "$FAIL" == compile ]]; then touch "$out/build.ninja"; exit 1; fi
    if [[ "$FAIL" == configure ]]; then
      [[ -f "$HOME/local-image" && "$*" == *"--fresh"* ]] || exit 1
    fi
    mkdir -p "$out/Release"
    cp /bin/true "$out/Release/AyuGram"
    ;;
  *) exit 2 ;;
esac
""")
        for command in ("docker", "appimagetool"):
            (self.root / command).chmod(0o755)

    def build(self, failure, **env):
        return subprocess.run(
            ["make", "-j2", "all"], cwd=self.root, env=dict(self.env, FAIL=failure, **env),
            capture_output=True, text=True, timeout=90,
        )

    def test_successful_build_packages_both_files_without_local_image(self):
        result = self.build("", TDESKTOP_API_ID="123", TDESKTOP_API_HASH="0" * 32)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / "local-image").exists())
        output = self.root / "output"
        self.assertEqual(len((output / "SHA256SUMS").read_text().splitlines()), 2)
        subprocess.run(["sha256sum", "--strict", "-c", "SHA256SUMS"], cwd=output,
                       check=True, stdout=subprocess.DEVNULL)

    def test_actions_build_from_uploaded_files(self):
        module = "upstream/AyuGramDesktop"
        remote = self.root / "source"
        (self.root / module).rename(remote)
        self.git(self.root, "update-index", "--force-remove", "--", module)
        self.git(self.root, "config", "-f", ".gitmodules",
                 f"submodule.{module}.url", str(remote))
        for script in (self.root / "scripts").glob("*.sh"):
            script.chmod(0o644)
        self.git(self.root, "add", ".gitmodules", "VERSION.json", "scripts")
        self.git(self.root, "commit", "-qm", "Upload files")
        self.assertEqual(self.git(self.root, "ls-files", "--", module), "")
        result = self.build("", GITHUB_ACTIONS="true")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.git(self.root / module, "rev-parse", "HEAD"),
                         self.git(remote, "rev-parse", "HEAD"))
        self.assertTrue((self.root / "output/SHA256SUMS").is_file())

    def test_pull_failure_uses_local_image_and_packages_after_build(self):
        result = self.build("pull")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.root / "local-image").exists())
        self.assertTrue((self.root / "output/SHA256SUMS").is_file())

    def test_configuration_failure_retries_once(self):
        result = self.build("configure")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "docker.log").read_text().splitlines().count("build"), 1)

    def test_compile_error_does_not_repeat_the_build(self):
        result = self.build("compile")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("AyuGram build failed", result.stderr)
        self.assertFalse((self.root / "local-image").exists())
        self.assertFalse((self.root / "output").exists())

    def test_strip_failure_stops_packaging(self):
        tool = self.root / "strip"
        tool.write_text("#!/bin/sh\nexit 1\n")
        tool.chmod(0o755)
        result = self.build("", STRIP="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("stripping", result.stdout)
        self.assertFalse((self.root / "output").exists())

    def test_ldd_failure_stops_packaging(self):
        tool = self.root / "ldd"
        tool.write_text("#!/bin/sh\nexit 1\n")
        tool.chmod(0o755)
        result = self.build("")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ldd failed", result.stderr)
        self.assertFalse((self.root / "output").exists())

    def test_override_is_not_replaced(self):
        result = self.build("pull", TDESKTOP_IMAGE="example.invalid/custom:1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("failed to pull example.invalid/custom:1", result.stderr)
        self.assertFalse((self.root / "local-image").exists())

    def test_partial_api_configuration_fails_before_docker(self):
        result = self.build("", TDESKTOP_API_ID="123")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("set TDESKTOP_API_ID and TDESKTOP_API_HASH together", result.stderr)
        self.assertFalse((self.root / "docker.log").exists())

    def test_invalid_api_configuration_fails_before_docker(self):
        for api_id, api_hash in [("0", "0" * 32), ("123", "invalid")]:
            with self.subTest(api_id=api_id):
                result = self.build("", TDESKTOP_API_ID=api_id, TDESKTOP_API_HASH=api_hash)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("TDESKTOP_API_", result.stderr)
                self.assertFalse((self.root / "docker.log").exists())
