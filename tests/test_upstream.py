import argparse
import contextlib
import hashlib
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import HTTPError

from scripts import upstream


class SyncTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = patch.object(upstream, "ROOT", Path(tmp.name))
        root.start()
        self.addCleanup(root.stop)
        self.path = Path(tmp.name) / "VERSION.json"
        self.sha = "a" * 40
        self.pin = "example.invalid/build@sha256:" + "1" * 64
        self.path.write_text(json.dumps({
            "version": "1.0.0", "upstream_tag": "v1.0.0",
            "upstream_commit": self.sha, "docker_image": self.pin,
        }))
        upstream.git("init", "-q")
        upstream.stage_submodule(self.sha)
        upstream.git("add", "VERSION.json")
        self.release = {
            "tag_name": "v1.0.0", "draft": False,
            "assets": [
                {"name": name, "size": 42, "state": "uploaded"}
                for name in ("AyuGram-1.0.0-linux-x86_64.tar.xz",
                             "AyuGram-1.0.0-x86_64.AppImage", "SHA256SUMS")
            ],
        }

    def read(self):
        return json.loads(self.path.read_text())

    def sync(self, **kwargs):
        options = dict(tag="", check=False, force_build=False, release_repo="owner/repo")
        options.update(kwargs)
        with contextlib.redirect_stdout(io.StringIO()):
            return upstream.sync(self.read(), argparse.Namespace(**options))

    def test_file_upload_restores_only_missing_gitlink(self):
        upstream.git("update-index", "--force-remove", "--", upstream.MODULE)
        with self.assertRaisesRegex(ValueError, "--restore"):
            upstream.metadata(self.read())
        self.assertIsNone(upstream.gitlink())
        with contextlib.redirect_stdout(io.StringIO()):
            result = upstream.metadata(self.read(), restore=True)
        self.assertEqual(result["commit"], self.sha)
        self.assertEqual(upstream.gitlink(), self.sha)
        self.assertEqual(upstream.metadata(self.read()), result)
        other = dict(self.read(), upstream_commit="b" * 40)
        with self.assertRaisesRegex(ValueError, "points to"):
            upstream.metadata(other, restore=True)
        self.assertEqual(upstream.gitlink(), self.sha)

    def test_invalid_commit_cannot_create_a_gitlink(self):
        upstream.git("update-index", "--force-remove", "--", upstream.MODULE)
        for value in [None, "", "main", "0" * 40, "a" * 39, "x" * 40]:
            with self.subTest(value=value):
                data = dict(self.read(), upstream_commit=value)
                with self.assertRaisesRegex(ValueError, "invalid upstream_commit"):
                    upstream.metadata(data, restore=True)
                self.assertIsNone(upstream.gitlink())

    @patch.object(upstream, "api_get")
    def test_sync_repairs_uploaded_files_at_the_same_version(self, api):
        upstream.git("update-index", "--force-remove", "--", upstream.MODULE)
        upstream.git("rm", "-f", "--", ".gitmodules")
        api.return_value = {"object": {"type": "commit", "sha": self.sha}}
        self.assertEqual(self.sync(tag="1.0.0", check=True)["changed"], "true")
        self.assertIsNone(upstream.gitlink())
        self.assertFalse((upstream.ROOT / ".gitmodules").exists())
        result = self.sync(tag="1.0.0")
        self.assertEqual(result["should_build"], "true")
        self.assertEqual(upstream.gitlink(), self.sha)
        self.assertIn(upstream.MODULE, upstream.git("show", ":.gitmodules"))
        self.assertEqual(self.sync(tag="1.0.0", release_repo="")["changed"], "false")

    @patch.object(upstream, "api_get")
    def test_repair_skips_only_a_matching_published_build(self, api):
        ref = {"object": {"type": "commit", "sha": self.sha}}
        key = upstream.build_key()
        published = dict(self.release, body=f"<!-- build-inputs: {key} -->")
        for release, expected in [
            (published, "false"),
            (self.release, "true"),
            (dict(published, body=f"<!-- build-inputs: {'b' * 64} -->"), "true"),
            (dict(published, assets=[]), "true"),
        ]:
            with self.subTest(release=release):
                upstream.git("update-index", "--force-remove", "--", upstream.MODULE)
                api.side_effect = [ref, release]
                result = self.sync(tag="1.0.0")
                self.assertEqual(result["changed"], "true")
                self.assertEqual(result["should_build"], expected)
                self.assertEqual(upstream.gitlink(), self.sha)

    def test_restore_refuses_to_replace_uploaded_files(self):
        upstream.git("update-index", "--force-remove", "--", upstream.MODULE)
        path = upstream.ROOT / upstream.MODULE / "example.txt"
        path.write_text("keep this file")
        upstream.git("add", "--", upstream.MODULE)
        with self.assertRaisesRegex(ValueError, "expected a single gitlink"):
            upstream.metadata(self.read(), restore=True)
        self.assertEqual(path.read_text(), "keep this file")
        self.assertEqual(upstream.git("show", f":{upstream.MODULE}/example.txt"),
                         "keep this file")

    @patch.object(upstream, "api_get")
    def test_update_changes_gitlink_and_metadata_but_keeps_image(self, api):
        sha = "b" * 40
        api.side_effect = [
            {"tag_name": "v1.1.0"},
            {"object": {"type": "tag", "sha": "c" * 40}},
            {"object": {"type": "commit", "sha": sha}},
        ]
        result = self.sync()
        self.assertEqual(result["changed"], "true")
        self.assertEqual(result["should_build"], "true")
        self.assertEqual(upstream.gitlink(), sha)
        self.assertEqual(self.read()["docker_image"], self.pin)
        self.assertEqual(upstream.metadata(self.read()), {
            "version": "1.1.0", "tag": "v1.1.0", "commit": sha,
        })

    @patch.object(upstream, "api_get")
    def test_tag_depth_is_bounded(self, api):
        tag = {"object": {"type": "tag", "sha": "c" * 40}}
        commit = {"object": {"type": "commit", "sha": self.sha}}
        chain = [tag] * upstream.MAX_TAG_DEPTH
        api.side_effect = [*chain, commit]
        result = upstream.resolve("1.0.0")
        self.assertEqual(result["upstream_commit"], self.sha)

        api.reset_mock()
        api.side_effect = [*chain, tag, commit]
        with self.assertRaises(ValueError):
            self.sync(tag="1.0.0")
        self.assertEqual(api.call_count, upstream.MAX_TAG_DEPTH + 1)
        self.assertEqual(upstream.gitlink(), self.sha)

    @patch.object(upstream, "api_get")
    def test_invalid_tag_object_stops_before_another_request(self, api):
        for obj in [None, {"type": "tag", "sha": "invalid"}]:
            with self.subTest(obj=obj):
                api.reset_mock()
                api.return_value = {"object": obj}
                with self.assertRaises(ValueError):
                    upstream.resolve("1.0.0")
                api.assert_called_once()

    @patch.object(upstream, "api_get")
    def test_check_only_preserves_gitlink_and_metadata(self, api):
        before = self.read()
        api.return_value = {"object": {"type": "commit", "sha": "d" * 40}}
        result = self.sync(tag="1.1.0", check=True)
        self.assertEqual(result["tag"], "v1.1.0")
        self.assertEqual(self.read(), before)
        self.assertEqual(upstream.gitlink(), self.sha)

    @patch.object(upstream, "api_get")
    def test_stale_version_is_rejected_and_repaired(self, api):
        wrong = dict(self.read(), version="0.9.9")
        self.path.write_text(json.dumps(wrong))
        with self.assertRaises(ValueError):
            upstream.metadata(wrong)
        api.return_value = {"object": {"type": "commit", "sha": self.sha}}
        self.assertEqual(self.sync(tag="v1.0.0")["changed"], "true")
        self.assertEqual(self.read()["version"], "1.0.0")
        with self.assertRaises(ValueError):
            upstream.metadata(dict(self.read(), upstream_commit="f" * 40))

    @patch.object(upstream, "api_get")
    def test_unchanged_sources_retry_unfinished_releases(self, api):
        ref = {"object": {"type": "commit", "sha": self.sha}}
        assets = self.release["assets"]
        missing = HTTPError("https://example.invalid", 404, "missing", {}, None)
        for state in [
            missing, dict(self.release, draft=True), dict(self.release, assets=assets[:-1]),
            dict(self.release, assets=[dict(a, size=0) for a in assets]),
            dict(self.release, assets=[dict(a, state="starter") for a in assets]),
        ]:
            with self.subTest(state=state):
                api.side_effect = [ref, state]
                result = self.sync(tag="1.0.0")
                self.assertEqual(result["changed"], "false")
                self.assertEqual(result["should_build"], "true")
        api.side_effect = [ref, self.release, ref]
        self.assertEqual(self.sync(tag="1.0.0")["should_build"], "false")
        self.assertEqual(self.sync(tag="1.0.0", force_build=True)["should_build"], "true")

    @patch.object(upstream, "api_get")
    def test_rebuild_on_changed_scripts_but_not_readme(self, api):
        self.release["body"] = f"<!-- build-inputs: {upstream.build_key()} -->"
        api.return_value = self.release
        for filename, complete in [("README.md", True), ("Makefile", False)]:
            (upstream.ROOT / filename).write_text("test change")
            upstream.git("add", filename)
            self.assertEqual(upstream.release_complete("owner/repo", self.read()), complete)

    @patch.object(upstream, "api_get")
    def test_partial_overwrite_with_mixed_digests_is_retried(self, api):
        api.return_value = self.release
        tar, image, sums = self.release["assets"]
        tar["digest"] = "sha256:" + "1" * 64
        image["digest"] = "sha256:" + "2" * 64
        manifest = f"{'1' * 64}  {tar['name']}\n{'2' * 64}  {image['name']}\n"
        sums["digest"] = "sha256:" + hashlib.sha256(manifest.encode()).hexdigest()
        self.assertTrue(upstream.release_complete("owner/repo", self.read()))
        image["digest"] = "sha256:" + "3" * 64
        self.assertFalse(upstream.release_complete("owner/repo", self.read()))

    @patch.object(upstream, "api_get")
    def test_api_errors_are_not_missing_releases(self, api):
        api.side_effect = HTTPError("https://example.invalid", 403, "denied", {}, None)
        with self.assertRaises(HTTPError):
            upstream.release_complete("owner/repo", self.read())


if __name__ == "__main__":
    unittest.main()
