"""Check retry behavior at each GitHub release publication boundary."""
import hashlib
import os
import subprocess
from pathlib import Path
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import release


class TaggedPublicationTests(unittest.TestCase):
    def setUp(self):
        directory = self.enterContext(tempfile.TemporaryDirectory())
        self.paths = [Path(directory) / name for name in (release.BINARY_ARCHIVE, "SHA256SUMS.txt")]
        for path in self.paths:
            path.write_text(path.name)
        self.tag = "v1.2.3"
        self.sha = "a" * 40
        self.release = dict(id=42, name=self.tag, tag_name=self.tag, target_commitish=self.sha,
                            prerelease=False, draft=True, assets=[], html_url="release-url",
                            body=f"<!-- XcodeMCPKit release run 123 at {self.sha} -->\n\nGenerated notes")
        self.github = Mock()
        self.matches = self.enterContext(patch.object(release, "matching_releases", return_value=[self.release]))
        self.enterContext(patch.object(release, "check_tag", return_value=self.sha))

    def asset(self, path, state="uploaded"):
        return dict(name=path.name, state=state,
                    digest="sha256:" + hashlib.sha256(path.read_bytes()).hexdigest())

    def publish(self):
        release.publish_tagged(self.github, self.tag, self.sha, "123", self.paths,
                               dict(name=self.tag, body="Generated notes"))

    def test_publishes_the_same_draft_with_its_reviewed_title_and_body(self):
        self.release.update(name="Example release", body="## Example\n\n- Run `example` for “こんにちは”.\n")
        notes = release.release_notes(self.github, self.tag, self.sha)
        self.assertEqual(notes, dict(release_id=42, target=self.sha, content_digest=release.fingerprint(self.release)))
        self.github.api.assert_not_called()
        uploaded = dict(self.release, assets=[self.asset(path) for path in self.paths])
        self.github.api.side_effect = [uploaded, dict(uploaded, draft=False)]
        release.publish_tagged(self.github, self.tag, self.sha, "123", self.paths, notes)
        self.github.upload.assert_called_once_with(self.tag, self.paths)
        self.github.api.assert_called_with("releases/42", "PATCH", dict(
            release.publication_fields(self.release), draft=False, make_latest="legacy"))
        self.matches.return_value = [dict(uploaded, draft=False)]
        self.github.reset_mock()
        release.publish_tagged(self.github, self.tag, self.sha, "123", self.paths, notes)
        self.github.upload.assert_not_called()
        self.github.api.assert_not_called()

    def test_publishes_an_untitled_draft_with_an_explicit_empty_title(self):
        self.release.update(name=None, body="Reviewed notes", assets=[self.asset(path) for path in self.paths])
        notes = release.release_notes(self.github, self.tag, self.sha)
        self.github.api.side_effect = [self.release, dict(self.release, draft=False)]
        release.publish_tagged(self.github, self.tag, self.sha, "123", self.paths, notes)
        self.assertEqual(self.github.api.call_args.args[2]["name"], "")

    def test_generates_notes_only_when_the_tag_has_no_release(self):
        self.matches.return_value = []
        self.github.api.return_value = dict(name=self.tag, body="Generated notes")
        self.assertEqual(release.release_notes(self.github, self.tag, self.sha), self.github.api.return_value)
        self.github.api.assert_called_once_with("releases/generate-notes", "POST",
                                                dict(tag_name=self.tag, target_commitish=self.sha))

    def test_draft_must_match_the_tagged_source_and_have_notes(self):
        for changes in (dict(prerelease=True), dict(draft=False),
                        dict(body="  \n"), dict(body=None)):
            with self.subTest(changes=changes):
                self.matches.return_value = [dict(self.release, **changes)]
                with self.assertRaises(release.ReleaseError):
                    release.release_notes(self.github, self.tag, self.sha)
        self.github.api.assert_not_called()

    def test_draft_branch_must_point_to_the_tagged_commit_before_signing(self):
        self.release["target_commitish"] = "main"
        self.github.api.return_value = dict(sha="b" * 40)
        with self.assertRaisesRegex(release.ReleaseError, "does not point to"):
            release.release_notes(self.github, self.tag, self.sha)
        self.github.api.return_value = dict(sha=self.sha)
        notes = release.release_notes(self.github, self.tag, self.sha)
        self.github.api.assert_called_with("commits/main")
        self.assertEqual(notes["target"], self.sha)
        with self.assertRaises(release.ReleaseError):
            release.publish_tagged(self.github, self.tag, "b" * 40, "123", self.paths, notes)
        self.github.upload.assert_not_called()

    def test_publish_pins_the_commit_and_accepts_either_github_target_on_retry(self):
        self.release.update(target_commitish="main", body="Reviewed notes")
        self.github.api.return_value = dict(sha=self.sha)
        notes = release.release_notes(self.github, self.tag, self.sha)
        uploaded = dict(self.release, assets=[self.asset(path) for path in self.paths])
        for target in (self.sha, "main"):
            with self.subTest(target=target):
                self.matches.return_value = [self.release]
                published = dict(uploaded, draft=False, target_commitish=target)
                self.github.api.side_effect = [uploaded, published]
                release.publish_tagged(self.github, self.tag, self.sha, "123", self.paths, notes)
                self.assertEqual(self.github.api.call_args.args[2]["target_commitish"], self.sha)
                self.matches.return_value = [published]
                self.github.reset_mock()
                release.publish_tagged(self.github, self.tag, self.sha, "123", self.paths, notes)
                self.github.api.assert_not_called()
                self.github.upload.assert_not_called()

    def test_an_edited_replaced_or_deleted_draft_stops_publication(self):
        notes = release.release_notes(self.github, self.tag, self.sha)
        for matches in ([], [self.release, dict(self.release, id=43)], [dict(self.release, id=43)],
                        [dict(self.release, target_commitish="main")],
                        [dict(self.release, name="Changed")], [dict(self.release, body="Changed")]):
            with self.subTest(matches=matches):
                self.matches.return_value = matches
                with self.assertRaises(release.ReleaseError):
                    release.publish_tagged(self.github, self.tag, self.sha, "123", self.paths, notes)
        self.github.api.assert_not_called()
        self.github.upload.assert_not_called()

    def test_creates_draft_then_publishes_verified_assets(self):
        self.matches.return_value = []
        uploaded = dict(self.release, assets=[self.asset(path) for path in self.paths])
        self.github.api.side_effect = [self.release, uploaded, dict(uploaded, draft=False)]
        self.publish()
        self.assertEqual(self.github.api.call_args_list[0].args[0:2], ("releases", "POST"))
        self.assertTrue(self.github.api.call_args_list[0].args[2]["draft"])
        self.github.upload.assert_called_once_with(self.tag, self.paths)
        self.assertEqual(self.github.api.call_args.args[2]["make_latest"], "legacy")

    def test_prerelease_does_not_replace_latest(self):
        self.tag = "v1.2.3-rc.1"
        self.release.update(name=self.tag, tag_name=self.tag, prerelease=True, assets=[self.asset(path) for path in self.paths])
        self.github.api.side_effect = [self.release, dict(self.release, draft=False)]
        self.publish()
        self.assertEqual(self.github.api.call_args.args[2]["make_latest"], "false")

    def test_retries_incomplete_upload_on_existing_draft(self):
        uploaded = [self.asset(path) for path in self.paths]
        self.release["assets"] = [uploaded[0], self.asset(self.paths[1], "starter")]
        complete = dict(self.release, assets=uploaded)
        self.github.api.side_effect = [complete, dict(complete, draft=False)]
        self.publish()
        self.github.upload.assert_called_once_with(self.tag, self.paths[1:])
        self.assertEqual(self.github.api.call_args.args[2]["make_latest"], "legacy")

    def test_already_published_release_is_verified_without_writes(self):
        self.release.update(draft=False, assets=[self.asset(path) for path in self.paths])
        self.publish()
        self.github.upload.assert_not_called()
        self.github.api.assert_not_called()

    def test_rejects_unrelated_draft(self):
        self.release["body"] = "Release notes from a different run."
        with self.assertRaisesRegex(release.ReleaseError, "different publication"):
            self.publish()
        self.github.upload.assert_not_called()
        self.github.api.assert_not_called()

    def test_rejects_asset_with_wrong_digest(self):
        self.release["assets"] = [dict(self.asset(self.paths[0]), digest="sha256:wrong")]
        with self.assertRaisesRegex(release.ReleaseError, "does not match"):
            self.publish()
        self.github.upload.assert_not_called()
        self.github.api.assert_not_called()


class ReleaseSigningTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.prefix = self.root / "staged product"
        self.host = Path("libexec/XcodeMCPNativeHost.app")
        self.code = [Path("libexec/xcode-mcp-server"), Path("libexec/xcode-mcp-runtime/libSupport.dylib"),
                     self.host / "Contents/Frameworks/libHost.dylib",
                     self.host / "Contents/Resources/PreviewRenderer/macosx-arm64/XcodeMCPPreviewRenderer"]
        for path in [*self.code, self.host / "Contents/Resources/data.txt"]:
            (self.prefix / path).parent.mkdir(parents=True, exist_ok=True)
            (self.prefix / path).touch()
        (self.prefix / "bin").mkdir()
        (self.prefix / "bin/xcode-mcp-server").symlink_to("../libexec/xcode-mcp-server")
        self.calls = self.root / "calls"
        self.archive = self.root / release.BINARY_ARCHIVE
        self.env = dict(PATH=f"{self.root}:/usr/bin:/bin", APPLE_TEAM_ID="TEST", CALLS=str(self.calls))
        self.tool("codesign", 'echo "$@" >> "$CALLS"')

    def tool(self, name, script):
        path = self.root / name
        path.write_text("#!/bin/sh\nset -eu\n" + script + "\n")
        path.chmod(0o755)

    def signing(self, operation, *args, check=True):
        return subprocess.run(["/bin/bash", Path(release.__file__).with_name("sign-release.sh"),
                               operation, self.prefix, *args], env=self.env, capture_output=True, text=True, check=check)

    def test_signs_staged_targets_in_one_manager_request(self):
        self.tool("swift", 'printf "%s\\n" "$@" > "$CALLS.request"')
        output = self.root / "signed.zip"
        self.signing("sign", output, "client.swift")
        request = (self.root / "calls.request").read_text().splitlines()
        self.assertEqual(request[:4], ["client.swift", "TEST", str(self.prefix), str(output)])
        self.assertCountEqual(request[4:], [str(self.host), *map(str, self.code)])
        self.assertCountEqual(self.calls.read_text().splitlines(),
                              [f"--force --sign - --identifier com.lynnswap.XcodeMCPKit.{p.name} {self.prefix / p}"
                               for p in self.code])

    def test_manager_rejection_fails_the_signing_step(self):
        self.tool("swift", "exit 17")
        result = self.signing("sign", self.root / "signed.zip", "client.swift", check=False)
        self.assertEqual(result.returncode, 17)

    def test_packages_the_stapled_host_and_server_link(self):
        self.tool("xcrun", 'test "$1 $2" = "stapler staple"\ntouch "$3/ticket"')
        self.signing("package", self.archive)
        with tarfile.open(self.archive) as archive:
            self.assertTrue(archive.getmember(str(self.host / "ticket")).isfile())
            self.assertEqual(archive.getmember("bin/xcode-mcp-server").linkname, "../libexec/xcode-mcp-server")

    def test_verifies_nested_code_and_rejects_a_changed_host_identifier(self):
        self.tool("codesign", r"""
if [ "$1" = -d ]; then
    case "$3" in
        *.app) identifier=$HOST_ID ;;
        *) identifier=com.lynnswap.XcodeMCPKit.${3##*/} ;;
    esac
    echo "$3" >> "$CALLS"
    echo "Identifier=$identifier"
    echo "TeamIdentifier=TEST"
    echo "Authority=Developer ID Application: Fixture"
    echo "CodeDirectory v=20500 flags=0x10000(runtime)"
    echo "Timestamp=Example"
fi""")
        self.tool("xcrun", 'test "$1 $2" = "stapler validate"')
        self.tool("spctl", 'test "$1" = "--assess"')
        self.env["HOST_ID"] = "com.lynnswap.XcodeMCPNativeHost"
        self.signing("verify")
        self.assertCountEqual(self.calls.read_text().splitlines(),
                              [str(self.prefix / path) for path in [self.host, *self.code]])
        self.env["HOST_ID"] = "org.example.bundle"
        self.assertNotEqual(self.signing("verify", check=False).returncode, 0)
