"""Exercise release failure recovery without building or publishing real assets."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest

SOURCE_ROOT = Path(__file__).resolve().parents[2]


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="VJDeck release tests ")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.remote = self.root / "origin.git"
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.log = self.root / "commands.log"
        self.env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}",
                        TEST_LOG=str(self.log), TEST_MARKERS=str(self.root / "releases"))
        self.git("init", "--initial-branch=main")
        self.git("config", "user.email", "release-test@example.com")
        self.git("config", "user.name", "Release Test")
        self.git("config", "commit.gpgsign", "false")
        self.git("config", "tag.gpgsign", "false")
        subprocess.run(["git", "init", "--bare", str(self.remote)], check=True, capture_output=True)
        (self.repo / "scripts").mkdir()
        for name in ["release.sh", "build-dmg.sh"]:
            shutil.copy2(SOURCE_ROOT / "scripts" / name, self.repo / "scripts" / name)
        # release.sh reads the pinned Deno from here; the hash is the fixture Deno's.
        (self.repo / "scripts/fetch-web-tools.sh").write_text(
            'DENO_VERSION="2.9.6"\n'
            f'DENO_BINARY_SHA256="{hashlib.sha256(b"deno fixture\n").hexdigest()}"\n')
        # The weak-link check reads the executables' load commands, and the fixture app has none.
        check = self.repo / "scripts/check-weak-frameworks.sh"
        check.write_text("#!/bin/bash\n"
                         "printf 'check-weak-frameworks %s\\n' \"$*\" >> \"$TEST_LOG\"\n"
                         "[ \"${TEST_STRONG_LINK:-0}\" != 1 ] || "
                         "{ echo 'MusicUnderstanding: strongly linked' >&2; exit 1; }\n")
        check.chmod(0o755)
        (self.repo / "Resources").mkdir()
        self.info = self.repo / "Resources/Info.plist"
        self.info.write_bytes(plistlib.dumps({"CFBundleShortVersionString": "1.5.4", "CFBundleVersion": "1.5.4"}))
        (self.repo / ".gitignore").write_text("build/\n")
        (self.repo / "CHANGELOG.md").write_text("# Changelog\n\n## [1.5.5] - 2026-10-09\n\nUpdate notes.\n")
        self.git("add", ".")
        self.git("commit", "-m", "Fixture")
        self.git("remote", "add", "origin", str(self.remote))
        self.git("push", "-u", "origin", "main")
        self.initial_head = self.git("rev-parse", "HEAD")
        # Releases are recorded per repository and tag in TEST_MARKERS/<owner_repo>@<tag>, listing their
        # asset names; uploaded files are kept in <marker>.d. TEST_READONLY and TEST_FAIL_PUBLISH name
        # the repository.
        self.stub("gh", r'''
printf 'gh %s\n' "$*" >> "$TEST_LOG"
repo=""
prev=""
for arg in "$@"; do [ "$prev" = -R ] && repo=$arg; prev=$arg; done
mkdir -p "$TEST_MARKERS"
marker="$TEST_MARKERS/$(printf '%s' "$repo" | tr / _)@${3:-}"
record_assets() {
  mkdir -p "$marker.d"
  shift 3
  for arg in "$@"; do
    case "$arg" in -*) break ;; esac
    basename "$arg" >> "$marker"
    cp -R "$arg" "$marker.d/"
  done
}
case "$1 $2" in
  'auth status') exit 0 ;;
  'api repos/'*)
    if [ "$2" = "repos/${TEST_READONLY:-none}" ]; then echo false; else echo true; fi ;;
  'release view')
    [ -f "$marker" ] || exit 1
    # TEST_FAIL_PART_LOOKUPS=N fails the first N lookups of parts releases, like a network error.
    if [ "$repo" = vjdeck/cef ] && [ -n "${TEST_FAIL_PART_LOOKUPS:-}" ]; then
      count=$(( $(cat "$TEST_MARKERS/lookups" 2>/dev/null || echo 0) + 1 ))
      echo "$count" > "$TEST_MARKERS/lookups"
      [ "$count" -gt "$TEST_FAIL_PART_LOOKUPS" ] || exit 1
    fi
    [ -f "$marker" ] || exit 1
    # The --jq filter of part_release: "draft" (<marker>.draft exists) or "published", then the names.
    case " $* " in
      *" --json "*'if .isDraft'*)
        if [ -f "$marker.draft" ]; then echo draft; else echo published; fi
        cat "$marker" ;;
      *" --json "*) exit 2 ;;
    esac ;;
  'release edit')
    case " $* " in *" --draft=false "*) rm -f "$marker.draft" ;; esac ;;
  'release create')
    if [ "$repo" = "${TEST_TERM_PUBLISH:-none}" ]; then
      touch "$marker"
      kill -TERM "$PPID"
      sleep 0.5
      exit 1
    fi
    if [ "$repo" = "${TEST_FAIL_PUBLISH:-none}" ]; then
      [ "${TEST_PARTIAL:-0}" != 1 ] || touch "$marker"
      exit 1
    fi
    : > "$marker"
    record_assets "$@" ;;
  'release upload') record_assets "$@" ;;
  *) exit 1 ;;
esac
''')
        # ARCHS=x86_64 is the separate Intel build: no Chromium unless TEST_INTEL_CEF=1.
        self.stub("xcodebuild", r'''
printf 'xcodebuild %s\n' "$*" >> "$TEST_LOG"
[ "${TEST_FAIL_BUILD:-0}" != 1 ] || exit 2
# TEST_SIGNAL_BUILD=TERM stops release.sh, the parent of build-dmg.sh, like a timeout does.
if [ -n "${TEST_SIGNAL_BUILD:-}" ]; then
  release="$(ps -o ppid= -p "$PPID" | tr -d ' ')"
  kill -"$TEST_SIGNAL_BUILD" "$release"
  # Closing a terminal signals the script and then its whole process group. The test must have
  # started release.sh in its own session, so that the group is not the test's.
  if [ "${TEST_SIGNAL_GROUP:-0}" = 1 ]; then
    sleep 0.004
    kill -"$TEST_SIGNAL_BUILD" -- "-$release"
  fi
  sleep 0.5
  exit 2
fi
intel=0
while [ "$#" -gt 0 ]; do
  if [ "$1" = -derivedDataPath ]; then derived=$2; shift; fi
  [ "$1" != ARCHS=x86_64 ] || intel=1
  shift
done
app="$derived/Build/Products/Release/VJDeck.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Helpers" "$app/Contents/Frameworks" "$app/Contents/Resources"
printf 'executable fixture\n' > "$app/Contents/MacOS/VJDeck"
for lib in libavcodec libavfilter libavformat libavutil libswresample libswscale; do
  printf 'dylib fixture\n' > "$app/Contents/Frameworks/$lib.dylib"
done
printf 'ffmpeg fixture\n' > "$app/Contents/Resources/ffmpeg"
[ "${TEST_NO_DENO:-0}" = 1 ] || printf '%s\n' "${TEST_DENO_CONTENT:-deno fixture}" > "$app/Contents/Helpers/deno"
[ "$intel" = 1 ] && [ "${TEST_INTEL_NO_UPDATE_HELPER:-0}" = 1 ] \
  || printf 'helper fixture\n' > "$app/Contents/Helpers/VJDeckUpdateSwap"
chmod 755 "$app/Contents/MacOS/VJDeck" "$app/Contents/Resources/ffmpeg" "$app"/Contents/Helpers/*
cp Resources/Info.plist "$app/Contents/Info.plist"
[ "$intel" = 0 ] || [ "${TEST_INTEL_CEF:-0}" = 1 ] || exit 0
mkdir -p "$app/Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Libraries"
ln -s A "$app/Contents/Frameworks/Chromium Embedded Framework.framework/Versions/Current"
ln -s Versions/Current/Libraries "$app/Contents/Frameworks/Chromium Embedded Framework.framework/Libraries"
touch "$app/Contents/Frameworks/Chromium Embedded Framework.framework/Libraries/libcef_sandbox.dylib"
''')
        # `lipo -archs FILE`: x86_64 inside the Intel build's DerivedData, arm64 elsewhere.
        # TEST_INTEL_ARM64_DENO=1 leaves the Apple silicon Deno in the Intel app.
        self.stub("lipo", r'''
printf 'lipo %s\n' "$*" >> "$TEST_LOG"
case "$2" in
  */DerivedData-x86_64/*/Helpers/deno) [ "${TEST_INTEL_ARM64_DENO:-0}" = 1 ] && echo arm64 || echo x86_64 ;;
  */DerivedData-x86_64/*) echo x86_64 ;;
  *) echo arm64 ;;
esac
''')
        # `codesign --force --deep` re-signs the app's Deno like the real one does: build-dmg.sh must
        # put the original back. TEST_ADHOC_DENO=1 makes the built Deno ad-hoc signed.
        self.stub("codesign", r'''
printf 'codesign %s\n' "$*" >> "$TEST_LOG"
case "$*" in *libcef_sandbox.dylib) [ "${TEST_BAD_SANDBOX_LIB:-0}" != 1 ] ;; esac
for arg in "$@"; do last=$arg; done
case "$*" in
  '--force --deep '*) [ ! -f "$last/Contents/Helpers/deno" ] || echo 're-signed deno' > "$last/Contents/Helpers/deno" ;;
  "-dv "*/deno) [ "${TEST_ADHOC_DENO:-0}" != 1 ] || echo 'Signature=adhoc' >&2 ;;
esac
# Release-script CDHash lookup: a fixed hash per part, printed to stderr like codesign.
if [ "$1" = -d ] && [ "$2" = -vvv ]; then
  case "$*" in
    *.framework) echo "CDHash=839e1ec4967628e59f059784a31af07445e2bc3f" >&2 ;;
    */deno) echo "CDHash=9a40af4080d33ad2c8a64c86265e0571ebce2e19" >&2 ;;
  esac
fi
''')
        self.stub("hdiutil", r'''
printf 'hdiutil %s\n' "$*" >> "$TEST_LOG"
prev=""
for arg in "$@"; do
  [ "$prev" != -srcfolder ] || printf 'dmg root: %s\n' "$(ls -A "$arg" | tr '\n' ' ')" >> "$TEST_LOG"
  case "$arg" in *.dmg) printf 'fixture dmg\n' > "$arg" ;; esac
  prev=$arg
done
''')

    def supplied_app(self):
        """An already built app with the files build-dmg.sh requires, for --app."""
        app = self.root / "Supplied/VJDeck.app"
        contents = app / "Contents"
        for name in ["MacOS/VJDeck", "Resources/ffmpeg", "Helpers/deno", "Helpers/VJDeckUpdateSwap"] + [
                f"Frameworks/{lib}.dylib" for lib in
                ["libavcodec", "libavfilter", "libavformat", "libavutil", "libswresample", "libswscale"]]:
            path = contents / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("fixture\n")
            path.chmod(0o755)
        return app

    def stub(self, name, script):
        path = self.bin / name
        path.write_text("#!/bin/bash\nset -eu\n" + script)
        path.chmod(0o755)

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, check=True,
                              capture_output=True, text=True).stdout.strip()

    def release(self, *args, **changes):
        return subprocess.run(["bash", "scripts/release.sh", *(args or ["patch"])],
                              cwd=self.repo, env=dict(self.env, **changes),
                              capture_output=True, text=True, timeout=20)

    def version(self):
        return plistlib.loads(self.info.read_bytes())["CFBundleShortVersionString"]

    def test_missing_changelog_stops_even_dry_run(self):
        (self.repo / "CHANGELOG.md").write_text("## [1.5.4]\nOld notes.\n")
        result = self.release("patch", "--dry-run")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("add a ## [1.5.5] section", result.stderr)
        self.assertEqual(self.version(), "1.5.4")
        self.assertFalse(self.log.exists())

    def test_empty_notes_are_rejected(self):
        (self.repo / "CHANGELOG.md").write_text("## [1.5.5]\n\n## [1.5.4]\nOld notes.\n")
        result = self.release("patch", "--dry-run")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must contain release notes", result.stderr)

    def test_dry_run_does_not_build_or_publish(self):
        result = self.release("patch", "--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Next version:    1.5.5", result.stdout)
        self.assertIn("Assets:          VJDeck.dmg, VJDeck-1.5.5.zip, VJDeck-1.5.5-slim.zip, "
                      "VJDeck-1.5.5-components.json, VJDeck-Intel.dmg, VJDeck-1.5.5-x86_64.zip", result.stdout)
        self.assertIn("Parts:           Deno from Deno 2.9.6's release; others from vjdeck/cef",
                      result.stdout)
        self.assertEqual(self.version(), "1.5.4")
        self.assertFalse(self.log.exists())

    def test_write_access_is_checked_before_version_change(self):
        result = self.release(TEST_READONLY="vjdeck/app")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("needs write access to vjdeck/app", result.stderr)
        self.assertEqual(self.version(), "1.5.4")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.initial_head)
        self.assertNotIn("xcodebuild", self.log.read_text())

    def test_existing_release_stops_before_version_change(self):
        markers = self.root / "releases"
        markers.mkdir()
        (markers / "vjdeck_app@v1.5.5").touch()
        result = self.release()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("release already exists in vjdeck/app: v1.5.5", result.stderr)
        self.assertEqual(self.version(), "1.5.4")

    def test_release_is_not_mirrored_to_the_site_repository(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("vjdeck/site", self.log.read_text())
        self.assertNotIn("vjdeck/site", result.stdout)

    def test_build_failure_restores_version_without_committing(self):
        result = self.release(TEST_FAIL_BUILD="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("version file was restored", result.stderr)
        self.assertEqual(self.version(), "1.5.4")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.initial_head)
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_a_signal_during_the_build_restores_the_version(self):
        for signal in ["TERM", "HUP"]:
            for run in [self.release, self.beta]:
                with self.subTest(signal=signal, run=run.__name__):
                    result = run(TEST_SIGNAL_BUILD=signal)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("version file was restored", result.stderr)
                    self.assertEqual(self.git("status", "--porcelain"), "")
                    self.assertEqual(self.git("rev-parse", "HEAD"), self.initial_head)

    def test_a_second_signal_does_not_stop_the_recovery(self):
        # Several runs, because the second signal can also come after the recovery.
        for signal in ["HUP", "TERM"] * 3:
            with self.subTest(signal=signal):
                result = subprocess.run(["bash", "scripts/release.sh", "patch"], cwd=self.repo,
                                        env=dict(self.env, TEST_SIGNAL_BUILD=signal, TEST_SIGNAL_GROUP="1"),
                                        capture_output=True, text=True, timeout=20, start_new_session=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("version file was restored", result.stderr)
                self.assertEqual(self.git("status", "--porcelain"), "")

    def test_a_signal_while_publishing_prints_the_recovery_commands(self):
        result = self.release(TEST_TERM_PUBLISH="vjdeck/app")
        self.assertNotEqual(result.returncode, 0)
        self.assertRegex(result.stderr, r"gh release edit v1\.5\.5 .+ --draft=false\n")
        self.assertNotIn("Published", result.stdout)

    def test_publish_failure_keeps_assets_and_prints_completion_commands(self):
        result = self.release(TEST_FAIL_PUBLISH="vjdeck/app")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("git push --atomic origin main v1.5.5", result.stderr)
        self.assertRegex(result.stderr, r"gh release create v1\.5\.5 .+ -R vjdeck/app --title v1\.5\.5 --notes-file")
        self.assertEqual(self.version(), "1.5.5")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.git("rev-parse", "origin/main"))
        self.assertTrue((self.repo / "build/release/VJDeck-1.5.5.zip").exists())
        self.assertTrue((self.repo / "build/release/VJDeck.dmg").exists())

    def test_partial_publish_prints_upload_and_notes_recovery(self):
        result = self.release(TEST_FAIL_PUBLISH="vjdeck/app", TEST_PARTIAL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertRegex(result.stderr, r"gh release upload v1\.5\.5 .+ -R vjdeck/app --clobber")
        # An interrupted create leaves a draft: the edit must publish it.
        self.assertRegex(result.stderr, r"gh release edit v1\.5\.5 -R vjdeck/app .+ --draft=false\n")

    def test_push_failure_keeps_local_commit_and_prints_recovery(self):
        hook = self.remote / "hooks/pre-receive"
        hook.write_text("#!/bin/sh\nexit 1\n")
        hook.chmod(0o755)
        result = self.release()
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.version(), "1.5.5")
        self.assertEqual(self.git("rev-parse", "origin/main"), self.initial_head)
        self.assertEqual(self.git("rev-parse", "v1.5.5^{}"), self.git("rev-parse", "HEAD"))
        self.assertIn("git push --atomic origin main v1.5.5", result.stderr)
        self.assertNotIn("gh release create v1.5.5", self.log.read_text())

    def test_success_uses_shared_build_and_matching_zip_and_notes(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Published https://github.com/vjdeck/app/releases/tag/v1.5.5", result.stdout)
        self.assertEqual(self.version(), "1.5.5")
        log = self.log.read_text()
        # One Apple silicon build and one separate Intel build, each with its own DMG.
        self.assertEqual(log.count("xcodebuild "), 2)
        self.assertEqual(log.count("hdiutil "), 2)
        self.assertIn("VJDeck-1.5.5.zip", log)
        creates = [line for line in log.splitlines() if line.startswith("gh release create")]
        # The new CEF part goes to the parts repository before the app release.
        self.assertEqual([line.split(" -R ")[1].split()[0] for line in creates], ["vjdeck/cef", "vjdeck/app"])
        self.assertEqual((self.repo / "build/release/notes-1.5.5.md").read_text().strip(), "Update notes.")
        extracted = self.root / "extracted"
        subprocess.run(["/usr/bin/ditto", "-x", "-k", str(self.repo / "build/release/VJDeck-1.5.5.zip"), str(extracted)], check=True)
        version = plistlib.loads((extracted / "VJDeck.app/Contents/Info.plist").read_bytes())["CFBundleShortVersionString"]
        self.assertEqual(version, "1.5.5")

    CEF_TAG = "cef-839e1ec49676"
    CEF_URL = f"https://github.com/vjdeck/cef/releases/download/{CEF_TAG}/CEF.zip"
    DENO_URL = "https://github.com/denoland/deno/releases/download/v2.9.6/deno-aarch64-apple-darwin.zip"

    def unpack(self, zip_path):
        folder = self.root / "unpacked" / zip_path.name
        subprocess.run(["/usr/bin/ditto", "-x", "-k", str(zip_path), str(folder)], check=True)
        return folder

    def test_parts_download_from_outside_the_app_release(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stderr)
        out = self.repo / "build/release"
        log = self.log.read_text()
        create = next(line for line in log.splitlines()
                      if line.startswith("gh release create v1.5.5"))
        for name in ["VJDeck.dmg", "VJDeck-1.5.5.zip", "VJDeck-1.5.5-slim.zip", "VJDeck-1.5.5-components.json"]:
            self.assertIn(str(out / name), create)
        self.assertNotIn("CEF.zip", create)
        self.assertNotIn("Deno.zip", create)
        manifest = json.loads((out / "VJDeck-1.5.5-components.json").read_text())
        self.assertEqual(manifest, {"format": 1, "slim": "VJDeck-1.5.5-slim.zip", "components": [
            {"name": "CEF", "path": "Contents/Frameworks/Chromium Embedded Framework.framework",
             "cdhash": "839e1ec4967628e59f059784a31af07445e2bc3f", "asset": "CEF.zip", "url": self.CEF_URL},
            {"name": "Deno", "path": "Contents/Helpers/deno",
             "cdhash": "9a40af4080d33ad2c8a64c86265e0571ebce2e19",
             "asset": "deno-aarch64-apple-darwin.zip", "url": self.DENO_URL},
        ]})
        # CEF goes to its own release in the parts repository, once; Deno is never uploaded.
        # The part release must not take the repository's Latest badge from the CEF engine build.
        part_create = next(l for l in log.splitlines() if l.startswith(f"gh release create {self.CEF_TAG} "))
        self.assertIn("-R vjdeck/cef ", part_create)
        self.assertIn("--latest=false", part_create)
        app_create = next(l for l in log.splitlines() if l.startswith("gh release create v1.5.5 "))
        self.assertNotIn("--latest", app_create)
        self.assertNotIn("deno", "\n".join(l for l in log.splitlines() if "vjdeck/cef" in l).lower())
        part = self.root / "releases" / f"vjdeck_cef@{self.CEF_TAG}.d/CEF.zip"
        self.assertTrue((self.unpack(part) / "Chromium Embedded Framework.framework/Libraries").is_symlink())
        self.assertFalse((out / "slim").exists())
        self.assertFalse((out / "parts").exists())

        slim = self.unpack(out / "VJDeck-1.5.5-slim.zip") / "VJDeck.app/Contents"
        self.assertTrue((slim / "Info.plist").exists())
        self.assertFalse((slim / "Frameworks/Chromium Embedded Framework.framework").exists())
        self.assertFalse((slim / "Helpers/deno").exists())
        full = self.unpack(out / "VJDeck-1.5.5.zip") / "VJDeck.app/Contents"
        self.assertEqual((full / "Helpers/deno").read_text(), "deno fixture\n",
                         "the app keeps Deno as released, not the copy --deep re-signed")

    def test_a_part_already_in_the_parts_repository_is_not_uploaded_again(self):
        markers = self.root / "releases"
        markers.mkdir()
        (markers / f"vjdeck_cef@{self.CEF_TAG}").write_text("CEF.zip\n")
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stderr)
        log = self.log.read_text()
        self.assertNotIn(f"gh release create {self.CEF_TAG}", log)
        self.assertNotIn("gh release upload", log)
        manifest = json.loads((self.repo / "build/release/VJDeck-1.5.5-components.json").read_text())
        self.assertEqual(manifest["components"][0]["url"], self.CEF_URL)

    def test_a_part_release_without_its_zip_gets_the_upload(self):
        markers = self.root / "releases"
        markers.mkdir()
        (markers / f"vjdeck_cef@{self.CEF_TAG}").write_text("")
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stderr)
        log = self.log.read_text()
        self.assertNotIn(f"gh release create {self.CEF_TAG}", log)
        # A published release is only added to, never clobbered.
        self.assertRegex(log, rf"gh release upload {self.CEF_TAG} .+/CEF\.zip -R vjdeck/cef\n")
        self.assertNotIn("--clobber", log)

    def test_a_draft_part_release_is_uploaded_to_and_published(self):
        markers = self.root / "releases"
        markers.mkdir()
        marker = markers / f"vjdeck_cef@{self.CEF_TAG}"
        marker.write_text("CEF.zip\n")
        (markers / f"vjdeck_cef@{self.CEF_TAG}.draft").touch()
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stderr)
        log = self.log.read_text()
        self.assertRegex(log, rf"gh release upload {self.CEF_TAG} .+/CEF\.zip -R vjdeck/cef --clobber\n")
        self.assertIn(f"gh release edit {self.CEF_TAG} -R vjdeck/cef --draft=false --latest=false", log)
        self.assertFalse((markers / f"vjdeck_cef@{self.CEF_TAG}.draft").exists())
        self.assertLess(log.index("--draft=false"), log.index("gh release create v1.5.5"))

    def test_a_published_part_survives_a_failed_first_lookup(self):
        markers = self.root / "releases"
        markers.mkdir()
        (markers / f"vjdeck_cef@{self.CEF_TAG}").write_text("CEF.zip\n")
        result = self.release(TEST_FAIL_PART_LOOKUPS="1")
        self.assertEqual(result.returncode, 0, result.stderr)
        log = self.log.read_text()
        self.assertNotIn("gh release upload", log)
        self.assertNotIn(f"gh release create {self.CEF_TAG}", log)
        self.assertIn(f"{self.CEF_TAG} is already in vjdeck/cef", result.stdout)

    def test_unreadable_part_release_never_replaces_the_published_zip(self):
        markers = self.root / "releases"
        markers.mkdir()
        (markers / f"vjdeck_cef@{self.CEF_TAG}").write_text("CEF.zip\n")
        result = self.release(TEST_FAIL_PART_LOOKUPS="2", TEST_FAIL_PUBLISH="vjdeck/cef")
        self.assertNotEqual(result.returncode, 0)
        log = self.log.read_text()
        self.assertNotIn("gh release upload", log)
        self.assertIn(f"gh release create {self.CEF_TAG}", log, "an unreadable release goes to create, which fails")
        self.assertEqual((markers / f"vjdeck_cef@{self.CEF_TAG}").read_text(), "CEF.zip\n")
        self.assertEqual(self.version(), "1.5.4")
        self.assertNotIn("gh release create v1.5.5", log)

    def test_part_upload_failure_stops_before_committing(self):
        result = self.release(TEST_FAIL_PUBLISH="vjdeck/cef")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("version file was restored", result.stderr)
        self.assertEqual(self.version(), "1.5.4")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.initial_head)
        self.assertNotIn("gh release create v1.5.5", self.log.read_text())

    def test_parts_repository_write_access_is_checked_before_version_change(self):
        result = self.release(TEST_READONLY="vjdeck/cef")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("needs write access to vjdeck/cef", result.stderr)
        self.assertEqual(self.version(), "1.5.4")
        self.assertNotIn("xcodebuild", self.log.read_text())

    def test_a_deno_other_than_the_pinned_release_stops_before_committing(self):
        result = self.release(TEST_DENO_CONTENT="patched deno")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("is not Deno 2.9.6 as released", result.stderr)
        self.assertEqual(self.version(), "1.5.4")
        self.assertNotIn("gh release create", self.log.read_text())

    def test_an_ad_hoc_signed_deno_stops_before_signing(self):
        result = self.release(TEST_ADHOC_DENO="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("deno must keep Deno's own signature", result.stderr)
        self.assertNotIn("codesign --force", self.log.read_text())
        self.assertEqual(self.version(), "1.5.4")

    def test_packaging_re_signs_everything_but_deno_then_seals_the_original(self):
        app = self.supplied_app()
        (app / "Contents/Helpers/deno").write_text("deno fixture\n")
        libraries = app / "Contents/Frameworks/Chromium Embedded Framework.framework/Libraries"
        libraries.mkdir(parents=True)
        (libraries / "libcef_sandbox.dylib").write_text("fixture")
        result = subprocess.run(["bash", "scripts/build-dmg.sh", "--app", str(app), "--output", str(self.root / "out.dmg")],
                                cwd=self.repo, env=self.env, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((app / "Contents/Helpers/deno").read_text(), "deno fixture\n")
        log = self.log.read_text()
        signs = [line for line in log.splitlines() if line.startswith("codesign --force")]
        self.assertEqual(signs, [f"codesign --force --deep --sign - {app}", f"codesign --force --sign - {app}"])
        self.assertIn("dmg root: Applications VJDeck.app \n", log, "the set-aside Deno stays out of the DMG")

    def test_intel_app_ships_as_its_own_dmg_and_zip_without_chromium(self):
        result = self.release()
        self.assertEqual(result.returncode, 0, result.stderr)
        out = self.repo / "build/release"
        log = self.log.read_text()
        intel_builds = [line for line in log.splitlines() if line.startswith("xcodebuild ") and "ARCHS=x86_64" in line]
        self.assertEqual(len(intel_builds), 1)
        self.assertIn("DerivedData-x86_64", intel_builds[0])
        create = next(line for line in log.splitlines() if line.startswith("gh release create v1.5.5"))
        for name in ["VJDeck-Intel.dmg", "VJDeck-1.5.5-x86_64.zip"]:
            self.assertIn(str(out / name), create)
        self.assertTrue((out / "VJDeck-Intel.dmg").exists())
        intel = self.root / "intel"
        subprocess.run(["/usr/bin/ditto", "-x", "-k", str(out / "VJDeck-1.5.5-x86_64.zip"), str(intel)], check=True)
        contents = intel / "VJDeck.app/Contents"
        self.assertEqual(plistlib.loads((contents / "Info.plist").read_bytes())["CFBundleShortVersionString"], "1.5.5")
        self.assertFalse((contents / "Frameworks/Chromium Embedded Framework.framework").exists())

    def test_intel_app_with_chromium_stops_before_committing(self):
        result = self.release(TEST_INTEL_CEF="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must not contain Chromium Embedded Framework", result.stderr)
        self.assertEqual(self.version(), "1.5.4")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.initial_head)
        self.assertNotIn("gh release create", self.log.read_text())

    def test_intel_app_with_apple_silicon_code_stops_before_committing(self):
        result = self.release(TEST_INTEL_ARM64_DENO="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Contents/Helpers/deno has no x86_64 code", result.stderr)
        self.assertEqual(self.version(), "1.5.4")
        self.assertNotIn("gh release create", self.log.read_text())

    def test_intel_app_without_the_update_helper_stops_before_committing(self):
        result = self.release(TEST_INTEL_NO_UPDATE_HELPER="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing Contents/Helpers/VJDeckUpdateSwap", result.stderr)
        self.assertFalse((self.repo / "build/release/VJDeck-Intel.dmg").exists())
        self.assertEqual(self.version(), "1.5.4")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.initial_head)
        self.assertNotIn("gh release create", self.log.read_text())

    def test_missing_part_stops_before_committing(self):
        result = self.release(TEST_NO_DENO="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing Contents/Helpers/deno", result.stderr)
        self.assertFalse((self.repo / "build/release/slim").exists(), "the staging copy is removed")
        self.assertEqual(self.version(), "1.5.4")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.initial_head)
        self.assertNotIn("gh release create", self.log.read_text())

    def test_packaging_an_app_without_the_cef_sandbox_library_fails_before_signing(self):
        app = self.supplied_app()
        (app / "Contents/Frameworks/Chromium Embedded Framework.framework/Libraries").mkdir(parents=True)
        result = subprocess.run(["bash", "scripts/build-dmg.sh", "--app", str(app), "--output", str(self.root / "out.dmg")],
                                cwd=self.repo, env=self.env, capture_output=True, text=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("libcef_sandbox.dylib", result.stderr)
        log = self.log.read_text() if self.log.exists() else ""
        self.assertNotIn("codesign", log)
        self.assertNotIn("hdiutil", log)
        self.assertFalse((self.root / "out.dmg").exists())

    def test_packaging_an_app_with_an_invalid_cef_sandbox_library_fails_before_signing(self):
        app = self.supplied_app()
        libraries = app / "Contents/Frameworks/Chromium Embedded Framework.framework/Libraries"
        libraries.mkdir(parents=True)
        (libraries / "libcef_sandbox.dylib").write_text("not code")
        result = subprocess.run(["bash", "scripts/build-dmg.sh", "--app", str(app), "--output", str(self.root / "out.dmg")],
                                cwd=self.repo, env=dict(self.env, TEST_BAD_SANDBOX_LIB="1"),
                                capture_output=True, text=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("invalid code signature", result.stderr)
        log = self.log.read_text()
        self.assertNotIn("codesign --force", log)
        self.assertNotIn("hdiutil", log)
        self.assertFalse((self.root / "out.dmg").exists())

    def test_packaging_a_strongly_linked_app_fails_before_signing(self):
        app = self.supplied_app()
        libraries = app / "Contents/Frameworks/Chromium Embedded Framework.framework/Libraries"
        libraries.mkdir(parents=True)
        (libraries / "libcef_sandbox.dylib").write_text("fixture")
        result = subprocess.run(["bash", "scripts/build-dmg.sh", "--app", str(app), "--output", str(self.root / "out.dmg")],
                                cwd=self.repo, env=dict(self.env, TEST_STRONG_LINK="1"),
                                capture_output=True, text=True, timeout=20)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("MusicUnderstanding", result.stderr)
        log = self.log.read_text()
        self.assertIn(f"check-weak-frameworks {app}", log)
        self.assertNotIn("codesign", log)
        self.assertNotIn("hdiutil", log)
        self.assertFalse((self.root / "out.dmg").exists())

    def beta(self, *args, **changes):
        notes = self.root / "beta notes.md"
        notes.write_text("Beta notes.\n")
        return self.release("1.6.0-b1", "--notes-file", str(notes), *args, **changes)

    def test_beta_ships_every_file_as_a_prerelease_without_a_version_commit(self):
        result = self.beta()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Published https://github.com/vjdeck/app/releases/tag/v1.6.0-b1", result.stdout)
        out = self.repo / "build/beta-1.6.0-b1"
        log = self.log.read_text().splitlines()
        create = next(line for line in log if line.startswith("gh release create v1.6.0-b1 "))
        self.assertTrue(create.endswith(" --prerelease"), create)
        for name in ["VJDeck.dmg", "VJDeck-1.6.0-b1.zip", "VJDeck-1.6.0-b1-slim.zip",
                     "VJDeck-1.6.0-b1-components.json", "VJDeck-Intel.dmg", "VJDeck-1.6.0-b1-x86_64.zip"]:
            self.assertIn(str(out / name), create)
        self.assertEqual((out / "notes-1.6.0-b1.md").read_text(), "Beta notes.\n")
        manifest = json.loads((out / "VJDeck-1.6.0-b1-components.json").read_text())
        self.assertEqual(manifest["slim"], "VJDeck-1.6.0-b1-slim.zip")
        for name in ["VJDeck-1.6.0-b1.zip", "VJDeck-1.6.0-b1-slim.zip", "VJDeck-1.6.0-b1-x86_64.zip"]:
            info = plistlib.loads((self.unpack(out / name) / "VJDeck.app/Contents/Info.plist").read_bytes())
            self.assertEqual((info["CFBundleShortVersionString"], info["CFBundleVersion"]), ("1.6.0-b1", "1.6.0"))
        # Only the tag is new, on the commit that was there.
        self.assertEqual(self.version(), "1.5.4")
        self.assertEqual(self.git("status", "--porcelain"), "")
        self.assertEqual(self.git("rev-parse", "HEAD"), self.initial_head)
        self.assertEqual(self.git("ls-remote", "origin", "refs/heads/main").split()[0], self.initial_head)
        self.assertEqual(self.git("ls-remote", "origin", "refs/tags/v1.6.0-b1^{}").split()[0], self.initial_head)
        self.assertFalse((self.repo / "build/release").exists(), "the stable files are left alone")

    def test_stable_release_is_not_a_prerelease(self):
        self.assertEqual(self.release().returncode, 0)
        self.assertNotIn("--prerelease", self.log.read_text())

    def test_beta_dry_run(self):
        result = self.beta("--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Next version:    1.6.0-b1", result.stdout)
        self.assertIn("Prerelease:      yes, without a version commit", result.stdout)
        self.assertNotIn("Bump version", result.stdout)
        self.assertIn("VJDeck-1.6.0-b1-slim.zip, VJDeck-1.6.0-b1-components.json", result.stdout)
        self.assertFalse(self.log.exists())

    def test_beta_notes_path_is_relative_to_the_starting_folder(self):
        (self.repo / "Resources/notes.md").write_text("Beta notes.\n")
        result = subprocess.run(["bash", "../scripts/release.sh", "1.6.0-b1", "--notes-file", "notes.md", "--dry-run"],
                                cwd=self.repo / "Resources", env=self.env, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_beta_needs_notes_and_a_newer_version(self):
        notes = self.root / "notes.md"
        notes.write_text("\n")
        for args, message in [
                (["1.6.0-b1"], "a beta needs its release notes"),
                (["1.6.0-b1", "--notes-file"], "--notes-file needs a file"),
                (["1.6.0-b1", "--notes-file", str(self.root / "none.md")], "cannot read the release notes"),
                (["1.6.0-b1", "--notes-file", str(notes)], "must contain release notes"),
                (["1.5.4-b2", "--notes-file", str(notes)], "must be greater than current version 1.5.4"),
                (["1.6.0-b0", "--notes-file", str(notes)], "is not x.y.z or x.y.z-bN"),
                (["1.6.0-rc1", "--notes-file", str(notes)], "is not x.y.z or x.y.z-bN"),
                (["1.5.5", "--notes-file", str(notes)], "--notes-file is only for betas")]:
            with self.subTest(args=args):
                result = self.release(*args, "--dry-run") if args[-1] != "--notes-file" else self.release(*args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)

    def test_beta_build_failure_restores_the_version(self):
        result = self.beta(TEST_FAIL_BUILD="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("version file was restored", result.stderr)
        self.assertEqual(self.git("status", "--porcelain"), "")
        self.assertEqual(self.git("tag"), "")

    def test_beta_publish_failure_prints_commands_that_push_only_the_tag(self):
        result = self.beta(TEST_FAIL_PUBLISH="vjdeck/app")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("git push --atomic origin v1.6.0-b1\n", result.stderr)
        self.assertRegex(result.stderr, r"gh release create v1\.6\.0-b1 .+ --notes-file \S.* --prerelease\n")
        self.assertEqual(self.git("status", "--porcelain"), "")

    def test_beta_partial_publish_recovery_stays_a_prerelease(self):
        result = self.beta(TEST_FAIL_PUBLISH="vjdeck/app", TEST_PARTIAL="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertRegex(result.stderr, r"gh release edit v1\.6\.0-b1 .+ --draft=false --prerelease\n")

    def test_beta_push_failure_leaves_the_tag_and_the_version_file(self):
        hook = self.remote / "hooks/pre-receive"
        hook.write_text("#!/bin/sh\nexit 1\n")
        hook.chmod(0o755)
        result = self.beta()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("git push --atomic origin v1.6.0-b1\n", result.stderr)
        self.assertEqual(self.git("rev-parse", "v1.6.0-b1^{}"), self.initial_head)
        self.assertEqual(self.git("status", "--porcelain"), "")
        self.assertNotIn("gh release create v1.6.0-b1", self.log.read_text())


if __name__ == "__main__":
    unittest.main(verbosity=2)
