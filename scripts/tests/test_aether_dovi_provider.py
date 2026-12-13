"""Synthetic rejection tests for the real-provider inspector; no compiler or network."""
import importlib.util
import json
import os
from pathlib import Path
import shutil
import stat
import struct
import subprocess
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("dovi_provider", ROOT / "scripts/aether-dovi-provider.py")
provider = importlib.util.module_from_spec(spec)
spec.loader.exec_module(provider)
SDK = 27 << 16
SYMBOLS = ["dovi_parse_fixture", "dovi_free_fixture"]


def macho(*, cpu=0x1000007, platform=8, minimum=17 << 16, sdk=SDK,
          names=SYMBOLS, weak=False, empty=False, out_of_code=False):
    code = b"\xc3" * (0 if empty else max(1, len(names)))
    commands_size = 152 + 24 + 24
    code_offset = 32 + commands_size
    strings = b"\0"
    entries = b""
    for index, name in enumerate(names):
        entries += struct.pack("<IBBHQ", len(strings), 0x0f, 1, 0x80 if weak else 0,
                               0xffff if out_of_code else 0x1000 + index)
        strings += b"_" + name.encode() + b"\0"
    segment = struct.pack("<II16sQQQQIIII", 0x19, 152, b"__TEXT", 0x1000, len(code),
                          code_offset, len(code), 7, 5, 1, 0)
    segment += struct.pack("<16s16sQQIIIIIIII", b"__text", b"__TEXT", 0x1000,
                           len(code), code_offset, 0, 0, 0, 0x80000400, 0, 0, 0)
    version = struct.pack("<6I", 0x32, 24, platform, minimum, sdk, 0)
    symtab = struct.pack("<6I", 2, 24, code_offset + len(code), len(names),
                         code_offset + len(code) + len(entries), len(strings))
    header = struct.pack("<8I", 0xfeedfacf, cpu, 3, 1, 3, commands_size, 0, 0)
    return header + segment + version + symtab + code + entries + strings


def member(body, name="fixture.o"):
    encoded = name.encode()
    if len(encoded) > 15:
        body = encoded + body
        encoded = ("#1/" + str(len(encoded))).encode()
    header = encoded.ljust(16) + b"0".ljust(12) + b"0".ljust(6) + b"0".ljust(6)
    header += b"100644".ljust(8) + str(len(body)).encode().ljust(10) + b"`\n"
    return header + body + (b"\n" if len(body) & 1 else b"")


def archive(*bodies):
    return b"!<arch>\n" + b"".join(member(body) for body in bodies)


class ProviderInspectionTests(unittest.TestCase):
    def inspect(self, body):
        return provider.archive(body, SYMBOLS, SDK)

    def test_real_code_shape_accepts_all_requested_strong_definitions(self):
        receipt = self.inspect(archive(macho()))
        self.assertEqual({name: 1 for name in SYMBOLS}, receipt["requiredSymbolOwners"])

    def test_every_member_must_have_the_right_cpu_platform_and_deployment(self):
        for changes in ({"cpu": 0x100000c}, {"platform": 7}, {"platform": 3},
                        {"platform": 1}, {"minimum": 16 << 16}, {"sdk": 26 << 16}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                self.inspect(archive(macho(), macho(names=[], **changes)))

    def test_weak_duplicate_missing_and_out_of_code_apis_are_rejected(self):
        for body in (archive(macho(weak=True)), archive(macho(), macho()),
                     archive(macho(names=SYMBOLS[:1])), archive(macho(out_of_code=True)),
                     archive(macho(empty=True))):
            with self.subTest(body=provider.sha(body)), self.assertRaises(ValueError):
                self.inspect(body)

    def test_legitimate_empty_text_data_object_is_not_a_false_rejection(self):
        self.assertEqual(2, len(self.inspect(archive(macho(), macho(names=[], empty=True)))["members"]))

    def test_index_prefix_cannot_hide_a_foreign_member(self):
        body = b"!<arch>\n" + member(macho()) + member(b"not an object", "__.SYMDEF_payload")
        with self.assertRaises(ValueError):
            self.inspect(body)

    def test_sdk_zero_is_limited_to_a_rust_codegen_member(self):
        with self.assertRaises(ValueError):
            self.inspect(archive(macho(sdk=0)))
        body = b"!<arch>\n" + member(macho(sdk=0), "fixture.rcgu.o")
        self.assertEqual(1, len(self.inspect(body)["members"]))

    def test_truncation_and_non_archive_inputs_fail(self):
        for body in (b"", b"!<arch>\n", archive(macho())[:-9], b"not a library"):
            with self.subTest(body=provider.sha(body)), self.assertRaises(ValueError):
                self.inspect(body)

    def test_header_tokens_preserve_abi_but_ignore_comments_and_whitespace(self):
        a = b"typedef struct { const int *field; } DoviFixture;"
        self.assertEqual(provider.tokens(a), provider.tokens(b"/* comment */ typedef struct{const int*field;}DoviFixture;"))
        self.assertNotEqual(provider.tokens(a), provider.tokens(a.replace(b"const ", b"")))
        self.assertNotEqual(provider.tokens(a), provider.tokens(a.replace(b"int", b"long")))

    def test_owned_paths_reject_escape_symlinks_and_existing_fresh_outputs(self):
        (ROOT / "app/build").mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=ROOT / "app/build") as directory:
            root = Path(directory).resolve()
            child = root / "fresh"
            provider.owned(child, root, fresh=True)
            for path in (root, root.parent / "outside", root / ".." / "escape"):
                with self.subTest(path=path), self.assertRaises(ValueError):
                    provider.owned(path, root, fresh=True)
            child.mkdir()
            with self.assertRaises(ValueError):
                provider.owned(child, root, fresh=True)
            link = root / "link"
            link.symlink_to(root.parent, target_is_directory=True)
            with self.assertRaises(ValueError):
                provider.owned(link / "escape", root)


class StagingPermissionTests(unittest.TestCase):
    def setUp(self):
        (ROOT / "app/build").mkdir(parents=True, exist_ok=True)
        self.temporary = tempfile.TemporaryDirectory(dir=ROOT / "app/build")
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.work = self.root / "extension"
        self.work.mkdir()

    @staticmethod
    def snapshot(root):
        return {str(path.relative_to(root)): (
            stat.S_IMODE(path.stat().st_mode),
            provider.sha(path.read_bytes()) if path.is_file() else None)
            for path in [root, *sorted(root.rglob("*"))]}

    def test_readonly_copy_replaces_only_staged_archive_and_plist(self):
        original = self.root / "original.xcframework"
        old = original / provider.OLD
        (old / "Headers").mkdir(parents=True)
        (old / "libdovi.a").write_bytes(b"original arm archive")
        (old / "Headers/dovi.h").write_bytes(b"original header")
        (original / "Info.plist").write_bytes(b"original plist")
        (original / "unknown.txt").write_bytes(b"unreviewed file retained")
        (original / "other-slice").mkdir()
        (original / "other-slice/library.a").write_bytes(b"unrelated archive")
        for path in original.rglob("*"):
            path.chmod(0o555 if path.is_dir() else 0o444)
        original.chmod(0o555)
        before = self.snapshot(original)
        staged = self.work / "Dovi.xcframework"
        shutil.copytree(original, staged)
        with provider.writable_staged_directory(staged, self.work):
            (staged / provider.OLD).rename(staged / provider.NEW)
        archive = staged / provider.NEW / "libdovi.a"
        old_inode = archive.stat().st_ino
        provider.replace_staged_file(archive, b"combined real-provider placeholder", self.work)
        provider.replace_staged_file(staged / "Info.plist", b"updated plist", self.work)
        self.assertNotEqual(old_inode, archive.stat().st_ino)
        self.assertEqual(b"combined real-provider placeholder", archive.read_bytes())
        self.assertEqual(b"updated plist", (staged / "Info.plist").read_bytes())
        self.assertEqual(before, self.snapshot(original))
        actual = self.snapshot(staged)
        self.assertEqual({name.replace(provider.OLD, provider.NEW, 1) for name in before}, set(actual))
        for name, (mode, digest) in before.items():
            moved = name.replace(provider.OLD, provider.NEW, 1)
            self.assertEqual(mode, actual[moved][0], moved)
            if name not in ("Info.plist", provider.OLD + "/libdovi.a"):
                self.assertEqual(digest, actual[moved][1], moved)
        self.assertEqual([], list(staged.rglob(".dovi-replace-*")))

    def test_replacement_failure_restores_modes_and_leaves_original_and_unknown_files(self):
        staged = self.work / "stage"
        staged.mkdir()
        target = staged / "libdovi.a"
        target.write_bytes(b"original")
        target.chmod(0o444)
        (staged / "unknown").write_bytes(b"keep")
        staged.chmod(0o555)
        before = self.snapshot(staged)
        with mock.patch.object(provider.os, "replace", side_effect=OSError("replacement refused")):
            with self.assertRaisesRegex(OSError, "replacement refused"):
                provider.replace_staged_file(target, b"replacement", self.work)
        self.assertEqual(before, self.snapshot(staged))

    def test_rename_failure_restores_readonly_staging_directory(self):
        staged = self.work / "stage"
        staged.mkdir()
        staged.chmod(0o555)
        with self.assertRaisesRegex(RuntimeError, "simulated rename failure"):
            with provider.writable_staged_directory(staged, self.work):
                raise RuntimeError("simulated rename failure")
        self.assertEqual(0o555, stat.S_IMODE(staged.stat().st_mode))

    def test_symlink_and_outside_targets_are_rejected_without_modification(self):
        external = self.root / "external"
        external.mkdir()
        target = external / "libdovi.a"
        target.write_bytes(b"original")
        target.chmod(0o444)
        external.chmod(0o555)
        (self.work / "file-link").symlink_to(target)
        (self.work / "directory-link").symlink_to(external, target_is_directory=True)
        before = self.snapshot(external)
        for path in (target, self.work / "file-link", self.work / "directory-link/libdovi.a"):
            with self.subTest(path=path), self.assertRaises(ValueError):
                provider.replace_staged_file(path, b"bad", self.work)
        for directory in (external, self.work / "directory-link", self.work):
            with self.subTest(directory=directory), self.assertRaises(ValueError):
                with provider.writable_staged_directory(directory, self.work):
                    self.fail("unsafe directory admitted")
        self.assertEqual(before, self.snapshot(external))

    def test_nonregular_target_and_symlink_xcframework_root_are_rejected(self):
        directory = self.work / "directory"
        directory.mkdir()
        with self.assertRaises(ValueError):
            provider.replace_staged_file(directory, b"bad", self.work)
        link = self.work / "root-link"
        link.symlink_to(directory, target_is_directory=True)
        with self.assertRaises(ValueError):
            provider.manifest(link)

    def test_extension_rejects_work_inside_inputs_before_any_tool_or_mutation(self):
        package = self.root / "package"
        built_provider = self.root / "provider"
        package.mkdir()
        built_provider.mkdir()
        for work in (package / "extension", built_provider / "extension"):
            with self.subTest(work=work), mock.patch.object(provider, "run") as run:
                with self.assertRaisesRegex(ValueError, "outside package and provider"):
                    provider.extend(package, built_provider, work)
                run.assert_not_called()
                self.assertFalse(work.exists())


# A commit otherwise starts `git maintenance run --auto` detached in the background, which adds and removes
# .git/objects/maintenance.lock while the fixture copies that .git.
NO_BACKGROUND_MAINTENANCE = {"maintenance.auto=false", "maintenance.autoDetach=false", "gc.auto=0", "gc.autoDetach=false"}


def git(directory, *args, **kwargs):
    environment = {**os.environ, "GIT_AUTHOR_DATE": "2026-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2026-01-01T00:00:00Z",
                   "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    settings = [part for setting in sorted(NO_BACKGROUND_MAINTENANCE) for part in ("-c", setting)]
    return subprocess.check_output(["git", "-C", str(directory), "-c", "user.name=fixture",
                                    "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false",
                                    *settings, *args],
                                   env=environment, text=True, **kwargs).strip()


CAPI = "pub fn dovi_parse_rpu() {}\n"
PATCH_BODY = (b"diff --git a/dolby_vision/src/capi.rs b/dolby_vision/src/capi.rs\n"
              b"--- a/dolby_vision/src/capi.rs\n+++ b/dolby_vision/src/capi.rs\n"
              b"@@ -1 +1,2 @@\n pub fn dovi_parse_rpu() {}\n+pub fn dovi_rpu_set_polynomial_mapping() {}\n")


def header(names):
    return "\n".join(f"int32_t {name}(void);" for name in names).encode()


class Listing(list):
    """A finished directory listing that os.scandir's callers can still use as a context manager."""

    def __enter__(self):
        return self

    def __exit__(self, *_):
        return False


def scandir_then(directory, change):
    """os.scandir that lists `directory`, then lets `change` act before the caller reads any entry."""
    listed = os.scandir

    def scandir(path="."):
        if isinstance(path, int) or Path(os.fspath(path)) != directory:
            return listed(path)
        with listed(path) as entries:
            listing = list(entries)
        return Listing(change(listing))
    return scandir


class PatchedSourceTests(unittest.TestCase):
    """LibDovi 2.2.0 adds one C function as a published patch; the patch and its tree are bound."""

    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name).resolve()
        self.source = self.root / "dovi-source"
        (self.source / "dolby_vision/src").mkdir(parents=True)
        (self.source / "dolby_vision/Cargo.lock").write_text("# fixture lock\n")
        (self.source / "dolby_vision/src/capi.rs").write_text(CAPI)
        # Like the real checkout's command line sources: a directory the patch never touches.
        (self.source / "src").mkdir()
        (self.source / "src/main.rs").write_text("fn main() {}\n")
        git(self.source, "init", "-q")
        git(self.source, "add", "-A")
        git(self.source, "commit", "-q", "-m", "fixture")
        self.package = self.root / "LibDovi"
        (self.package / "patches").mkdir(parents=True)
        (self.package / "patches" / provider.PATCH).write_bytes(PATCH_BODY)
        expected = self.root / "expected"
        shutil.copytree(self.source, expected, symlinks=True)
        git(expected, "update-index", "-q", "--refresh")
        git(expected, "apply", "--index", "-", input=PATCH_BODY.decode())
        pins = {"SOURCE": git(self.source, "rev-parse", "HEAD"), "SOURCE_TREE": git(self.source, "rev-parse", "HEAD^{tree}"),
                "LOCK": provider.sha((self.source / "dolby_vision/Cargo.lock").read_bytes()),
                "PATCH_SHA256": provider.sha(PATCH_BODY), "PATCHED_TREE": git(expected, "write-tree")}
        shutil.rmtree(expected)
        for name, value in pins.items():
            patcher = mock.patch.object(provider, name, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.patched = self.root / "patched-dovi-source"

    def test_published_patch_builds_a_bound_fresh_copy_and_leaves_the_pristine_source_clean(self):
        provider.prepare_patched(self.source, self.package, self.patched, self.root)
        provider.patched_clean(self.patched)
        provider.source_clean(self.source)
        self.assertIn("dovi_rpu_set_polynomial_mapping", (self.patched / "dolby_vision/src/capi.rs").read_text())
        self.assertEqual(CAPI, (self.source / "dolby_vision/src/capi.rs").read_text())

    def test_a_different_or_extra_patch_fails_before_any_copy(self):
        (self.package / "patches" / provider.PATCH).write_bytes(PATCH_BODY.replace(b"polynomial", b"polynomials"))
        with self.assertRaisesRegex(ValueError, "LibDovi C API patch changed"):
            provider.prepare_patched(self.source, self.package, self.patched, self.root)
        self.assertFalse(os.path.lexists(self.patched))
        (self.package / "patches" / provider.PATCH).write_bytes(PATCH_BODY)
        (self.package / "patches" / "0002-unreviewed.patch").write_bytes(PATCH_BODY)
        with self.assertRaisesRegex(ValueError, "LibDovi patch set changed"):
            provider.prepare_patched(self.source, self.package, self.patched, self.root)
        self.assertFalse(os.path.lexists(self.patched))

    def test_a_patch_with_the_reviewed_digest_but_another_result_tree_fails(self):
        with mock.patch.object(provider, "PATCHED_TREE", "0" * 40):
            with self.assertRaisesRegex(ValueError, "patched source tree differs"):
                provider.prepare_patched(self.source, self.package, self.patched, self.root)

    def test_patched_copy_cannot_change_after_preparation(self):
        provider.prepare_patched(self.source, self.package, self.patched, self.root)
        capi = self.patched / "dolby_vision/src/capi.rs"
        capi.write_text(capi.read_text() + "pub fn dovi_extra() {}\n")
        with self.assertRaisesRegex(ValueError, "differs from its reviewed index"):
            provider.patched_clean(self.patched)
        capi.write_text(CAPI + "pub fn dovi_rpu_set_polynomial_mapping() {}\n")
        provider.patched_clean(self.patched)
        (self.patched / "dolby_vision/build.rs").write_text("fn main() {}\n")
        with self.assertRaisesRegex(ValueError, "untracked patched source inputs"):
            provider.patched_clean(self.patched)

    def test_pristine_source_must_stay_clean(self):
        (self.source / "dolby_vision/src/capi.rs").write_text(CAPI + "// local edit\n")
        with self.assertRaisesRegex(ValueError, "dirty library source"):
            provider.prepare_patched(self.source, self.package, self.patched, self.root)
        self.assertFalse(os.path.lexists(self.patched))

    def assert_bound_copy_without_git_locks(self):
        provider.patched_clean(self.patched)
        provider.source_clean(self.source)
        self.assertEqual([], sorted((self.patched / ".git").rglob("*.lock")))
        # Only lock files inside .git stay behind; the source's own Cargo.lock is copied like any file.
        self.assertEqual((self.source / "dolby_vision/Cargo.lock").read_bytes(),
                         (self.patched / "dolby_vision/Cargo.lock").read_bytes())

    def test_a_git_lock_that_vanishes_during_the_copy_cannot_break_preparation(self):
        # Git's detached auto maintenance holds .git/objects/maintenance.lock for a moment. Here the lock
        # goes away after the copy has listed its directory and before the copy reads it, every time.
        lock = self.source / ".git/objects/maintenance.lock"
        lock.write_bytes(b"")

        def unlock(entries):
            lock.unlink()
            return entries

        with mock.patch.object(provider.shutil.os, "scandir", scandir_then(lock.parent, unlock)):
            provider.prepare_patched(self.source, self.package, self.patched, self.root)
        self.assertFalse(os.path.lexists(lock))
        self.assert_bound_copy_without_git_locks()

    def test_a_git_lock_present_during_the_copy_is_never_carried_into_the_patched_copy(self):
        # Another git process holds the source index lock while the copy runs. The copy must not inherit it:
        # a copied index.lock would refuse the copy's own index refresh. The source keeps its lock untouched.
        lock = self.source / ".git/index.lock"
        lock.write_bytes(b"")
        provider.prepare_patched(self.source, self.package, self.patched, self.root)
        self.assertTrue(lock.is_file())
        self.assert_bound_copy_without_git_locks()

    def test_an_object_missing_from_the_copy_still_fails_closed(self):
        # Only lock files are left behind. An object that vanishes mid-copy fails the copy itself. One the
        # copy never lists fails the first check that reads it: here write-tree, because the patch touches
        # this blob's directory. The next test covers an object no earlier check reads.
        blob = git(self.source, "rev-parse", "HEAD:dolby_vision/Cargo.lock")
        stored = self.source / ".git/objects" / blob[:2] / blob[2:]
        self.assertTrue(stored.is_file())
        saved = stored.read_bytes()

        def vanish(entries):
            stored.unlink()
            return entries

        def unseen(entries):
            return [entry for entry in entries if entry.name != stored.name]

        for label, change, failure in (("vanishes after listing", vanish, shutil.Error),
                                       ("never listed", unseen, subprocess.CalledProcessError)):
            with self.subTest(object=label):
                with mock.patch.object(provider.shutil.os, "scandir", scandir_then(stored.parent, change)), \
                        self.assertRaises(failure):
                    provider.prepare_patched(self.source, self.package, self.patched, self.root)
                if not stored.exists():
                    stored.write_bytes(saved)
                shutil.rmtree(self.patched)
        provider.source_clean(self.source)

    def test_an_object_no_other_check_reads_must_still_be_in_the_copy(self):
        # write-tree reuses the index's cached tree for a directory the patch leaves alone and never reads
        # its blobs, and the worktree checks hash files without reading objects. So the copy is checked for
        # every object of its base commit and of the reviewed tree.
        blob = git(self.source, "rev-parse", "HEAD:src/main.rs")
        stored = self.source / ".git/objects" / blob[:2] / blob[2:]
        copied = self.patched / ".git/objects" / blob[:2] / blob[2:]
        self.assertTrue(stored.is_file())

        def unseen(entries):
            return [entry for entry in entries if entry.name != stored.name]

        with mock.patch.object(provider.shutil.os, "scandir", scandir_then(stored.parent, unseen)), \
                self.assertRaisesRegex(ValueError, "patched source is missing objects"):
            provider.prepare_patched(self.source, self.package, self.patched, self.root)
        self.assertFalse(os.path.lexists(copied))
        shutil.rmtree(self.patched)
        provider.source_clean(self.source)
        # A prepared copy that loses such an object later fails the check-patched pass the same way.
        provider.prepare_patched(self.source, self.package, self.patched, self.root)
        copied.unlink()
        with self.assertRaisesRegex(ValueError, "patched source is missing objects"):
            provider.patched_clean(self.patched)

    def test_every_provider_git_command_keeps_background_maintenance_off(self):
        calls = []
        check_output, run = provider.subprocess.check_output, provider.subprocess.run

        def record_output(args, *rest, **options):
            calls.append([str(arg) for arg in args])
            return check_output(args, *rest, **options)

        def record_run(args, *rest, **options):
            calls.append([str(arg) for arg in args])
            return run(args, *rest, **options)

        with mock.patch.object(provider.subprocess, "check_output", record_output), \
                mock.patch.object(provider.subprocess, "run", record_run):
            provider.prepare_patched(self.source, self.package, self.patched, self.root)
            provider.package_owned(self.source, self.root)
        commands, unguarded = set(), []
        for argv in calls:
            self.assertEqual("git", argv[0], argv)
            settings, position = set(), 1
            while argv[position] in ("-c", "-C"):
                if argv[position] == "-c":
                    settings.add(argv[position + 1])
                position += 2
            commands.add(argv[position])
            if not NO_BACKGROUND_MAINTENANCE <= settings:
                unguarded.append(" ".join(argv[position:]))
        self.assertLessEqual({"rev-parse", "status", "ls-files", "update-index", "apply", "write-tree", "diff", "rev-list"},
                             commands)
        self.assertEqual([], unguarded)


class FixtureGitTests(unittest.TestCase):
    """The fixture copies .git right after a commit, so its git must never leave maintenance running."""

    def test_fixture_commits_never_start_git_maintenance(self):
        with tempfile.TemporaryDirectory() as directory:
            repository = Path(directory) / "repository"
            repository.mkdir()
            (repository / "file").write_text("fixture\n")
            trace = Path(directory) / "trace.json"
            with mock.patch.dict(os.environ, {"GIT_TRACE2_EVENT": str(trace)}):
                git(repository, "init", "-q")
                git(repository, "add", "-A")
                git(repository, "commit", "-q", "-m", "fixture")
            events = [json.loads(line) for line in trace.read_text().splitlines()]
        children = [event["argv"] for event in events if event["event"] == "child_start"]
        self.assertTrue(any(event["event"] == "cmd_name" and event["name"] == "commit" for event in events))
        self.assertEqual([], [argv for argv in children if "maintenance" in argv or "gc" in argv])


def producer_receipt(**changes):
    build = {"schema": 1, "sourceCommit": provider.SOURCE, "sourceTree": provider.SOURCE_TREE,
             "packageCommit": provider.PACKAGE, "patch": provider.PATCH, "patchSHA256": provider.PATCH_SHA256,
             "patchedTree": provider.PATCHED_TREE, "sourceFiles": {"dolby_vision/Cargo.lock": provider.LOCK},
             "toolchain": "nightly-2026-07-19", "cargoCVersion": "0.10.26+cargo-0.100.0",
             "compiled": True, "apiLinked": True, "runtimeTested": False}
    build.update(changes)
    return build


class ProducerReceiptTests(unittest.TestCase):
    def receipt(self, **changes):
        return producer_receipt(**changes)

    def test_receipt_binds_pristine_source_patch_and_patched_tree(self):
        provider.bind_build(self.receipt())
        for changes in ({"patchSHA256": "0" * 64}, {"patchedTree": provider.SOURCE_TREE}, {"patch": "0002-other.patch"},
                        {"sourceTree": provider.PATCHED_TREE}, {"sourceCommit": "0" * 40},
                        {"packageCommit": "0d7cce1d6836a30d13a3a2326e50a153af53f014"}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                provider.bind_build(self.receipt(**changes))
        missing = self.receipt()
        del missing["patchedTree"]
        with self.assertRaises(ValueError):
            provider.bind_build(missing)

    def test_pins_are_libdovi_2_2_0_over_pristine_libdovi_3_4_0(self):
        self.assertEqual(provider.PACKAGE, "caff700968700467c089a3f38c8b4180620518b5")
        self.assertEqual(provider.SOURCE, "d1abe0e27ff2c7ab3339614d06db9f8a058af6b2")
        self.assertEqual(provider.SOURCE_TREE, "b2183f7cc3d62918ad43b346835a2dab7d2ad875")
        self.assertEqual(provider.PATCHED_TREE, "3c3f66c2c0cc22c031e12826877c76cf9e321043")
        self.assertEqual(provider.PATCH_SHA256, "50355317552dc0c33ac696988b62e593d7a558dd7fa2c3e187fdcfbcd65e5fec")
        self.assertEqual(provider.LOCK, "5c9f344b8a49f684e409af8304e4e175618098c9b24ed8acafc5f1a469088814")
        self.assertEqual(provider.HEADER, "9ef6271409d990cf7d4253435bb429e13f704e212a761dd5af8fb0ffe43e24e6")
        self.assertEqual(provider.ARM, "dffba6fc6b535617a765d6371d2abc28b031633d909d048273a71bbb28f9688b")
        self.assertEqual(provider.API_ROSTER, 25)

    def test_api_roster_is_the_25_functions_of_libdovi_2_2_0(self):
        names = [f"dovi_fixture_{index}" for index in range(24)] + ["dovi_rpu_set_polynomial_mapping"]
        self.assertEqual(sorted(names), provider.api_symbols(header(names)))
        commented = header(names) + b"\n// int32_t dovi_commented_out(void);\n/* int32_t dovi_blocked(void); */"
        self.assertEqual(sorted(names), provider.api_symbols(commented))
        for changed in (names[:-1], names + ["dovi_new_function"]):
            with self.subTest(count=len(changed)), self.assertRaisesRegex(ValueError, "C API roster changed"):
                provider.api_symbols(header(changed))
        with self.assertRaisesRegex(ValueError, "C API roster changed"):
            provider.api_symbols(header([f"dovi_fixture_{index}" for index in range(25)]))

    def test_receipt_binds_lock_tools_and_completion_flags(self):
        for changes in ({"schema": 2}, {"sourceFiles": {"dolby_vision/Cargo.lock": "0" * 64}},
                        {"toolchain": "nightly-2026-07-20"}, {"toolchain": "stable"},
                        {"cargoCVersion": "0.10.27+cargo-0.101.0"}, {"compiled": False}, {"apiLinked": False},
                        {"runtimeTested": True}, {"compiled": 1}):
            with self.subTest(changes=changes), self.assertRaises(ValueError):
                provider.bind_build(self.receipt(**changes))
        for field in ("sourceTree", "packageCommit", "toolchain", "cargoCVersion", "runtimeTested"):
            missing = self.receipt()
            del missing[field]
            with self.subTest(missing=field), self.assertRaises((KeyError, ValueError)):
                provider.bind_build(missing)


ROSTER = sorted([f"dovi_fixture_{index:02d}" for index in range(24)] + ["dovi_rpu_set_polynomial_mapping"])
LINE_COMMENTED = b"\n// int32_t dovi_line_comment(void);\n"
BLOCK_COMMENTED = b"\n/* int32_t dovi_block(void);\n */\n"


class ApiRosterCommentTests(unittest.TestCase):
    def test_commented_declarations_of_either_style_never_count(self):
        commented = b"\n// int32_t dovi_line_comment(void);\n/* int32_t dovi_block_comment(void); */\n"
        with self.subTest(case="whole roster with both comment styles"):
            self.assertEqual(ROSTER, provider.api_symbols(header(ROSTER) + commented + BLOCK_COMMENTED))
        # 24 real names, the new LibDovi 2.2.0 function among them, so only the commented 25th could make up
        # the count.
        real = [name for name in ROSTER if name != "dovi_fixture_00"]
        self.assertEqual(len(real), 24)
        self.assertIn("dovi_rpu_set_polynomial_mapping", real)
        for label, extra in (("line comment", LINE_COMMENTED), ("multi-line block comment", BLOCK_COMMENTED)):
            with self.subTest(case=label), self.assertRaisesRegex(ValueError, "C API roster changed"):
                provider.api_symbols(header(real) + extra)


class RosterAndReceiptWiringTests(unittest.TestCase):
    """verify-provider and link-probe both go through the same roster and producer receipt checks."""

    def setUp(self):
        (ROOT / "app/build").mkdir(parents=True, exist_ok=True)
        temporary = tempfile.TemporaryDirectory(dir=ROOT / "app/build")
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name).resolve()
        self.package = root / "LibDovi"
        self.provider = root / "provider"
        (self.package / "Dovi.xcframework" / provider.OLD / "Headers").mkdir(parents=True)
        (self.package / "patches").mkdir(parents=True)
        (self.package / "patches" / provider.PATCH).write_bytes(PATCH_BODY)
        (self.provider / "install/include/libdovi").mkdir(parents=True)
        (self.provider / "install/lib/pkgconfig").mkdir(parents=True)
        (self.provider / "install/lib/pkgconfig/dovi.pc").write_text("Version: 3.4.0\n")
        (self.provider / "install/lib/libdovi.a").write_bytes(b"!<arch>\n")
        patcher = mock.patch.object(provider, "PATCH_SHA256", provider.sha(PATCH_BODY))
        patcher.start()
        self.addCleanup(patcher.stop)
        self.write_receipt()

    def write_receipt(self, **changes):
        (self.provider / "build-receipt.json").write_text(json.dumps(producer_receipt(**changes)))

    def use_header(self, names, extra=b""):
        body = header(names) + extra
        (self.package / "Dovi.xcframework" / provider.OLD / "Headers/dovi.h").write_bytes(body)
        (self.provider / "install/include/libdovi/rpu_parser.h").write_bytes(body)
        patcher = mock.patch.object(provider, "HEADER", provider.sha(body))
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_verify_provider_rejects_another_roster_or_an_unbound_receipt(self):
        with mock.patch.object(provider, "run", return_value=provider.PACKAGE):
            # A name in a line comment does not make up a missing declaration.
            for names, extra in ((ROSTER[:-1], b""), (ROSTER[:-1], LINE_COMMENTED),
                                 (ROSTER + ["dovi_new_function"], b""),
                                 ([name for name in ROSTER if name != "dovi_rpu_set_polynomial_mapping"] +
                                  ["dovi_fixture_24"], b"")):
                self.use_header(names, extra)
                with self.subTest(count=len(names), extra=extra), \
                        self.assertRaisesRegex(ValueError, "C API roster changed"):
                    provider.verify_provider(self.package, self.provider)
            self.use_header(ROSTER)
            self.write_receipt(packageCommit="0d7cce1d6836a30d13a3a2326e50a153af53f014")
            with self.assertRaisesRegex(ValueError, "unbound producer source/package"):
                provider.verify_provider(self.package, self.provider)
            self.write_receipt(patchedTree=provider.SOURCE_TREE)
            with self.assertRaisesRegex(ValueError, "unbound producer patch or patched tree"):
                provider.verify_provider(self.package, self.provider)
            self.write_receipt(toolchain="nightly-2026-07-20")
            with self.assertRaisesRegex(ValueError, "producer tool/source pins changed"):
                provider.verify_provider(self.package, self.provider)

    def test_link_probe_rejects_another_roster_before_writing_or_compiling(self):
        for names in (ROSTER[:-1], ROSTER + ["dovi_new_function"]):
            self.use_header(names)
            with self.subTest(count=len(names)), mock.patch.object(provider.subprocess, "run") as compile_and_link, \
                    self.assertRaisesRegex(ValueError, "C API roster changed"):
                provider.link_probe(self.package, self.provider, Path("/usr/bin/clang"), Path("/sdk"))
            compile_and_link.assert_not_called()
            self.assertFalse((self.provider / "probe.c").exists())


if __name__ == "__main__":
    unittest.main()
