"""Offline controls. All build processes are mocked and all fixture trees are disposable."""
import base64
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest
from unittest.mock import Mock, patch


SCRIPT = Path(__file__).resolve().parents[1] / 'native-media-hosted/cargo-c-host-operator.py'
SPEC = importlib.util.spec_from_file_location('cargo_c_operator', SCRIPT)
HOST = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(HOST)


def tar(files, compressed=False):
    data = io.BytesIO()
    with tarfile.open(fileobj=data, mode='w:gz' if compressed else 'w:') as archive:
        for name, body in files:
            row = tarfile.TarInfo(name)
            row.mode = 0o755 if name.endswith('.sh') else 0o644
            if body is None:
                row.type = tarfile.SYMTYPE
                row.linkname = '../escape'
            else:
                row.size = len(body)
            archive.addfile(row, io.BytesIO(body or b''))
    return data.getvalue()


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


class HostOperatorTests(unittest.TestCase):
    def setUp(self):
        self.workspace = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        registry = self.workspace / '.worktrees/REGISTRY.tsv'
        self.enterContext(patch.object(HOST.E, 'LOCAL_PROVIDER_REGISTRY', str(registry)))
        self.work = self.workspace / 'runner'
        self.dist = self.work / 'dist'
        self.dist.mkdir(parents=True)
        self.root = self.dist / 'dovi-inputs'
        self.bundle = self.workspace / 'bundle'
        self.bundle.mkdir()
        # Only the system's repository-independent raw blob reader can run.
        # Keep all build commands mocked, including unexpected child launches.
        popen = subprocess.Popen
        self.popen = Mock(spec=popen, side_effect=AssertionError('unexpected process'))

        def guarded(argv, *args, **kwargs):
            if argv == ['/usr/bin/git', 'hash-object', '--no-filters', '-t', 'blob', '--stdin']:
                self.assertEqual(kwargs['cwd'], '/')
                self.assertFalse(kwargs.get('shell'))
                self.assertEqual(kwargs['env'], {'PATH': '/usr/bin:/bin', 'GIT_CONFIG_NOSYSTEM': '1',
                                 'GIT_CONFIG_GLOBAL': os.devnull, 'GIT_TERMINAL_PROMPT': '0', 'LC_ALL': 'C'})
                return popen(argv, *args, **kwargs)
            return self.popen(argv, *args, **kwargs)

        self.enterContext(patch.object(subprocess, 'Popen', guarded))

    def fixture(self, files=None):
        files = files or [('build.sh', b'# inert'), ('src/lib.rs', b'// inert')]
        crate = tar([('fixture-1.0/' + name, raw) for name, raw in files], True)
        check = json.dumps({'files': {name: digest(raw) for name, raw in files if raw is not None},
                            'package': digest(crate)}).encode()
        row = {'path': 'crates/fixture-1.0.crate', 'name': 'fixture', 'version': '1.0',
               'bytes': len(crate), 'sha256': digest(crate), 'checksum': digest(crate),
               'checksumFile': {'path': 'vendor/fixture-1.0/.cargo-checksum.json',
                                'bodyBase64': base64.b64encode(check).decode(),
                                'sha256': digest(check), 'bytes': len(check)}}
        lock = ('[[package]]\nname="fixture"\nversion="1.0"\n'
                'source="registry+https://github.com/rust-lang/crates.io-index"\n'
                'checksum="' + digest(crate) + '"\n').encode()
        host = {'Cargo.lock': lock, 'Cargo.toml': b'[package]\nname="cargo-c"\nversion="0.10.26+cargo-0.100.0"\n',
                '.cargo_vcs_info.json': json.dumps({'git': {'sha1': HOST.E.DOVI_CARGO_C_COMMIT}}).encode()}
        archive = tar([(HOST.HOST_NAME + '/' + name, raw) for name, raw in host.items()], True)
        self.library_files = {'README.md': b'fixture', 'dolby_vision/Cargo.lock': lock,
                              'dolby_vision/src/lib.rs': b'// fixture'}
        blobs = []
        for name, raw in self.library_files.items():
            blobs.append(dict(path=name, size=len(raw), sha=HOST.E.git_object_id('blob', raw)))
        mapping = json.dumps({'commit': HOST.E.DOVI_SOURCE_COMMIT, 'tree': HOST.POLICY['sourceTree'],
                              'blobs': blobs}).encode()
        bodies = {'library-Cargo.lock': lock, 'std-Cargo.lock': lock, 'cargo-c-Cargo.lock': lock,
                  'source-map.json': mapping, HOST.HOST_NAME + '.crate': archive,
                  'vendor-index.json': json.dumps([row]).encode(),
                  'vendor-crates.tar': tar([(row['path'], crate)])}
        for name, body in bodies.items():
            (self.bundle / name).write_bytes(body)
        for name, body in [('DOVI_LIBRARY_LOCK_SHA', lock), ('DOVI_STD_LOCK_SHA', lock),
                           ('DOVI_CARGO_C_LOCK_SHA', lock), ('DOVI_CARGO_C_SHA', archive), ('DOVI_MAP_SHA', mapping)]:
            self.enterContext(patch.object(HOST.E, name, digest(body)))
        members = [{'path': k, 'bytes': len(v), 'sha256': digest(v), 'mode': 0o644} for k, v in host.items()]
        self.enterContext(patch.dict(HOST.POLICY, cargoCSourceMembers=members, cargoCSourceBytes=len(archive)))
        return row, crate

    def test_preparation_stays_within_the_registered_workspace(self):
        self.fixture()
        self.assertEqual(HOST.root_for(self.work), self.root)
        registry = self.bundle / '.worktrees/REGISTRY.tsv'
        with patch.object(HOST.E, 'LOCAL_PROVIDER_REGISTRY', str(registry)):
            with self.assertRaisesRegex(ValueError, 'workspace boundary'):
                HOST.prepare(self.work, self.bundle)
        self.assertFalse(self.root.exists())
        self.popen.assert_not_called()

    def test_prepare_offline_only_and_never_reuse(self):
        self.fixture()
        HOST.prepare(self.work, self.bundle)
        self.assertEqual((self.root / 'cargo-c-host-operator.py').read_bytes(), SCRIPT.read_bytes())
        source = self.root / 'host-source' / HOST.HOST_NAME
        self.assertEqual((source / 'Cargo.lock').read_bytes(), (self.bundle / 'cargo-c-Cargo.lock').read_bytes())
        self.assertTrue((self.root / 'vendor/fixture-1.0/build.sh').stat().st_mode & 0o111)
        config = (self.root / 'host-cargo-home/config.toml').read_text()
        self.assertIn('offline = true', config)
        self.assertIn(str(self.root / 'vendor'), config)
        for name in ('bootstrap-inputs.json', 'bootstrap-admission.json', 'host-target',
                     'cargo-c-install', 'inputs.json', 'admission.json', 'cargo-c-build.json'):
            self.assertFalse((self.root / name).exists())
        with self.assertRaises((ValueError, FileExistsError)):
            HOST.prepare(self.work, self.bundle)
        self.popen.assert_not_called()

    def test_host_recipe_binds_operator_without_running_it(self):
        self.assertEqual(digest(SCRIPT.read_bytes()), HOST.E.DOVI_BOOTSTRAP_OPERATOR_SHA)
        self.assertEqual(HOST.E.DOVI_BOOTSTRAP_OPERATOR_SHA, HOST.POLICY['bootstrapOperatorSHA256'])
        HOST.inventory(SCRIPT)
        self.popen.assert_not_called()

    def test_no_unbound_operator_execution(self):
        self.enterContext(patch.object(HOST.E, 'DOVI_BOOTSTRAP_OPERATOR_SHA', '0' * 64))
        with self.assertRaisesRegex(ValueError, 'operator'):
            HOST.plan(self.work, self.bundle / 'missing.json')
        with self.assertRaisesRegex(ValueError, 'operator'):
            HOST.build(self.work, self.bundle / 'missing.json', '0' * 64)
        self.popen.assert_not_called()

    def test_tampered_lock_and_archive_are_rejected(self):
        row, crate = self.fixture()
        path = self.bundle / 'std-Cargo.lock'
        original = path.read_bytes()
        path.write_bytes(original + b'# extra')
        with self.assertRaises(ValueError):
            HOST.prepare(self.work, self.bundle)
        path.write_bytes(original)
        for items in ([(row['path'], crate + b'!')], [(row['path'], crate)] * 2,
                      [(row['path'], crate), ('unknown', b'bad')]):
            with self.subTest(archive=len(items)):
                (self.bundle / 'vendor-crates.tar').write_bytes(tar(items))
                other = self.workspace / ('case' + str(len(list(self.workspace.iterdir()))))
                (other / 'dist').mkdir(parents=True)
                with self.assertRaises(ValueError):
                    HOST.prepare(other, self.bundle)
        self.popen.assert_not_called()

    def test_reject_unsafe_crate_even_with_fixture_checksum(self):
        for path, raw in [('../escape', b'bad'), ('alias', None)]:
            with self.subTest(path=path):
                self.fixture([(path, raw)])
                other = self.workspace / ('case' + str(len(list(self.workspace.iterdir()))))
                (other / 'dist').mkdir(parents=True)
                with self.assertRaises(ValueError):
                    HOST.prepare(other, self.bundle)
                self.assertFalse((other / 'dist/dovi-inputs/vendor/escape').exists())
        self.popen.assert_not_called()

    def test_mismatched_checksum_manifest(self):
        row, _ = self.fixture()
        row['checksumFile']['path'] = 'vendor/different/.cargo-checksum.json'
        (self.bundle / 'vendor-index.json').write_text(json.dumps([row]))
        with self.assertRaises(ValueError):
            HOST.prepare(self.work, self.bundle)
        self.popen.assert_not_called()

    def test_source_or_output_alias_and_ambient_config_rejected(self):
        self.fixture()
        alias = self.workspace / 'linked'
        alias.symlink_to(self.work)
        with self.assertRaises(ValueError):
            HOST.prepare(alias, self.bundle)
        self.root.symlink_to(self.bundle)
        with self.assertRaises((ValueError, FileExistsError)):
            HOST.prepare(self.work, self.bundle)
        self.root.unlink()
        (self.work / '.cargo').mkdir()
        (self.work / '.cargo/config').symlink_to(self.work / 'missing')
        with self.assertRaises(ValueError):
            HOST.prepare(self.work, self.bundle)
        self.assertFalse((self.bundle / 'vendor').exists())
        self.popen.assert_not_called()

    def test_recheck_actual_staged_bytes_and_private_configuration(self):
        self.fixture()
        HOST.prepare(self.work, self.bundle)
        captures = HOST.captured(self.root)
        files, rows = HOST.sources(captures, *((self.bundle / name).read_bytes() for name in
                                  ('source-map.json', 'library-Cargo.lock', 'std-Cargo.lock')))
        for rel in ('vendor/fixture-1.0/src/lib.rs', 'host-source/' + HOST.HOST_NAME + '/Cargo.toml',
                    'host-cargo-home/config.toml', SCRIPT.name):
            path = self.root / rel
            original = path.read_bytes()
            with self.subTest(path=rel), self.assertRaises(ValueError):
                path.write_bytes(original + b'!')
                HOST.verify_staged(self.root, files, captures, rows)
            path.write_bytes(original)
        (self.root / 'vendor/fixture-1.0/empty').mkdir()
        with self.assertRaises(ValueError):
            HOST.verify_staged(self.root, files, captures, rows)
        self.popen.assert_not_called()

    def test_ledger_rejects_links_escapes_and_hardlinks(self):
        link = self.bundle / 'link'
        link.symlink_to(self.work)
        for internal in (True, False):
            with self.assertRaises(ValueError):
                HOST.ledger(self.bundle, internal_links=internal)
        link.unlink()
        original = self.bundle / 'original'
        original.write_bytes(b'inert')
        link.symlink_to('original')
        self.assertEqual(HOST.ledger(self.bundle, internal_links=True)[0]['target'], 'original')
        with self.assertRaises(ValueError):
            HOST.ledger(self.bundle)
        link.unlink()
        os.link(original, link)
        with self.assertRaises(ValueError):
            HOST.ledger(self.bundle)

    def test_exact_sdk_set_and_only_permitted_physical_alias(self):
        spec = {}
        for name in ('iPhoneOS', 'iPhoneSimulator', 'MacOSX', 'AppleTVOS', 'AppleTVSimulator'):
            sdk = self.workspace / (name + '.sdk')
            (sdk / 'usr/lib').mkdir(parents=True)
            (sdk / 'SDKSettings.json').write_bytes(b'{"Version":"26.1"}')
            (sdk / 'usr/lib/libSystem.B.tbd').write_bytes(b'--- !tapi-tbd\n/usr/lib/libSystem.B.dylib')
            (sdk / 'usr/lib/libSystem.tbd').symlink_to('libSystem.B.tbd')
            spec[name.lower()] = {'selectedRoot': str(sdk),
                                  'nativeLibraries': {'-lSystem': 'usr/lib/libSystem.tbd'}}
        sdks = HOST.sdk_providers(spec)
        self.assertEqual(set(sdks), set(spec))
        self.assertEqual(set(sdks['macosx']['files'][0]), {'path', 'bytes', 'sha256'})
        with self.assertRaises(ValueError):
            HOST.sdk_providers({k: v for k, v in spec.items() if k != 'iphoneos'})
        link = sdk / 'usr/lib/libSystem.tbd'
        link.unlink()
        link.symlink_to(self.workspace / 'MacOSX.sdk/usr/lib/libSystem.B.tbd')
        with self.assertRaisesRegex(ValueError, 'alias'):
            HOST.sdk_providers(spec)

    def request(self):
        paths = {'appleTools': ('clang', 'ar'), 'hostNativeTools': ('clangxx', 'ranlib', 'make', 'perl', 'cmake')}
        pins = {group: {key: {'path': '/tools/' + key} for key in keys} for group, keys in paths.items()}
        pins.update(toolchainRoot='/tools/' + HOST.POLICY['selectedHostToolchain'],
                    sdks={'macosx': {'selectedRoot': '/SDKs/with space/MacOSX.sdk'}})
        return dict(pins, **HOST.command(self.root, pins))

    def planning_fixture(self):
        self.fixture()
        HOST.prepare(self.work, self.bundle)
        library = self.dist / HOST.E.DOVI_SOURCE_ROOT
        for name, raw in self.library_files.items():
            HOST.write(library / name, raw)
        HOST.write(library / '.git/fixture-only', b'ignored metadata')
        HOST.write(self.work / 'Sources/BuildScripts/dovi-source-map.json',
                   (self.bundle / 'source-map.json').read_bytes())
        spec = self.bundle / 'fixture-providers.json'
        spec.write_bytes(b'{}')
        toolchain = self.workspace / 'inert-toolchain'
        HOST.write(toolchain / HOST.STD_LOCK, (self.bundle / 'std-Cargo.lock').read_bytes())
        request = self.request()
        pins = {key: request[key] for key in ('appleTools', 'hostNativeTools', 'sdks')}
        pins.update(toolchainRoot=str(toolchain), toolchainNodes=[], sandboxExec={'path': '/no-executable'})
        self.enterContext(patch.object(HOST, 'bound_runner', return_value=self.root))
        self.enterContext(patch.object(HOST, 'providers', side_effect=lambda *_: dict(pins)))
        return library, spec

    def test_plan_exact_library_inventory_and_metadata_exception(self):
        library, spec = self.planning_fixture()
        for name in ('extra.rs', 'dolby_vision/src/extra.rs', 'dolby_vision/.git'):
            extra = library / name
            with self.subTest(extra=name), self.assertRaises(ValueError):
                extra.write_bytes(b'extra')
                HOST.snapshot(self.work, spec)
            extra.unlink()
        extra = library / 'unmapped'
        for target in (self.bundle, library / 'README.md', self.workspace / 'missing'):
            with self.subTest(target=target), self.assertRaises(ValueError):
                extra.symlink_to(target)
                HOST.snapshot(self.work, spec)
            extra.unlink()
        extra.mkdir()
        with self.assertRaises(ValueError):
            HOST.snapshot(self.work, spec)
        extra.rmdir()
        os.mkfifo(extra)
        with self.assertRaises(ValueError):
            HOST.snapshot(self.work, spec)
        extra.unlink()
        self.assertFalse((self.root / 'bootstrap-inputs.json').exists())
        result = HOST.plan(self.work, spec)
        self.assertEqual(result['bootstrapInputsSHA256'], digest((self.root / 'bootstrap-inputs.json').read_bytes()))
        self.assertFalse((self.root / 'bootstrap-admission.json').exists())
        self.popen.assert_not_called()

    def test_library_checks_raw_bytes_against_an_independent_known_git_blob(self):
        root = self.workspace / 'library'
        HOST.write(root / '.git/fixture-only', b'ignored metadata')
        path = root / 'README.md'
        HOST.write(path, b'fixture')
        blobs = [dict(path='README.md', size=7, sha='001f1993905d81b471eeaa840432cf35aedaea61')]
        HOST.verify_library(root, blobs)
        path.write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'official library body'):
            HOST.verify_library(root, blobs)
        self.popen.assert_not_called()

    def test_missing_changed_executable_or_aliased_library_files_and_metadata(self):
        library, spec = self.planning_fixture()
        path = library / 'README.md'
        raw = path.read_bytes()
        path.unlink()
        with self.assertRaises((ValueError, FileNotFoundError)):
            HOST.snapshot(self.work, spec)
        path.write_bytes(b'changed')
        with self.assertRaises(ValueError):
            HOST.snapshot(self.work, spec)
        path.write_bytes(raw)
        path.chmod(0o755)
        with self.assertRaises(ValueError):
            HOST.snapshot(self.work, spec)
        path.unlink()
        external = self.bundle / 'same-bytes'
        external.write_bytes(raw)
        for alias in (lambda: path.symlink_to(external), lambda: os.link(external, path)):
            alias()
            with self.assertRaises(ValueError):
                HOST.snapshot(self.work, spec)
            path.unlink()
        path.write_bytes(raw)
        metadata = library / '.git'
        metadata.rename(self.workspace / 'inert-metadata')
        metadata.symlink_to(self.workspace / 'inert-metadata')
        with self.assertRaises(ValueError):
            HOST.snapshot(self.work, spec)
        self.popen.assert_not_called()

    def test_changed_library_blocks_plan_and_execution_before_admission(self):
        library, spec = self.planning_fixture()
        extra = library / 'untracked'
        extra.write_bytes(b'extra')
        with self.assertRaises(ValueError):
            HOST.plan(self.work, spec)
        self.assertFalse((self.root / 'bootstrap-inputs.json').exists())
        extra.unlink()
        HOST.plan(self.work, spec)
        (self.root / 'bootstrap-admission.json').write_bytes(b'{}')
        extra.write_bytes(b'extra')
        with patch.object(HOST, 'admitted', side_effect=AssertionError('must check tree first')):
            with self.assertRaises(ValueError):
                HOST.build(self.work, spec, 'invalid')
        self.assertFalse((self.root / 'host-target').exists())
        self.popen.assert_not_called()

    def simulated_child(self, change):
        library, spec = self.planning_fixture()
        plan = HOST.plan(self.work, spec)
        # Only a placeholder is ever written. The mock models a caller past the
        # admission boundary for the real before/after source and receipt checks.
        (self.root / 'bootstrap-admission.json').write_bytes(b'{}')
        binding = dict(plan, bootstrapAdmissionSHA256=digest(b'{}'))
        self.enterContext(patch.object(HOST, 'admitted', return_value=binding))
        self.enterContext(patch.object(os, 'killpg', side_effect=ProcessLookupError))
        self.enterContext(patch.object(HOST, 'compiled_binary', return_value=b'inert test bytes'))
        child = Mock(pid=7801)
        def wait(timeout):
            if change and timeout == 600:
                (library / 'dolby_vision/src/new.rs').write_bytes(b'changed during simulated run')
            return 0
        child.wait.side_effect = wait
        self.popen.side_effect = None
        self.popen.return_value = child
        return HOST.build(self.work, spec, 'invalid')

    def test_unexpected_library_file_after_inert_child_prevents_publication(self):
        with self.assertRaises(ValueError):
            self.simulated_child(change=True)
        self.popen.assert_called_once()
        for name in ('cargo-c-build.json', 'inputs-payload.json', 'cargo-c-install'):
            self.assertFalse((self.root / name).exists())

    def test_unchanged_inert_child_outputs_unapproved_payload_only(self):
        result = self.simulated_child(change=False)
        self.popen.assert_called_once()
        payload = (self.root / 'inputs-payload.json').read_bytes()
        record = (self.root / 'cargo-c-build.json').read_bytes()
        self.assertEqual(result['inputsPayloadSHA256'], digest(payload))
        request = (self.root / 'bootstrap-inputs.json').read_bytes()
        snapshot = json.loads(request)
        self.assertEqual(snapshot['operatorSHA256'], digest(SCRIPT.read_bytes()))
        self.assertEqual(snapshot['policySHA256'], digest(HOST.POLICY_BODY))
        self.assertEqual(snapshot['recipeInventorySHA256'], digest((SCRIPT.parent / 'inputs.sha256').read_bytes()))
        self.assertEqual(json.loads(record)['bootstrapInputsSHA256'], digest(request))
        self.assertEqual(json.loads(record)['bootstrapAdmissionSHA256'], digest(b'{}'))
        self.assertEqual(json.loads(payload)['hostToolBuildSHA256'], digest(record))
        for emitted in (json.loads(payload), json.loads(record)):
            for key in snapshot.keys() & emitted.keys():
                self.assertTrue(HOST.E.dv_equal(snapshot[key], emitted[key]), key)
        self.assertEqual(json.loads(record)['cargoCinstallSHA256'], digest(b'inert test bytes'))
        self.assertEqual((self.root / 'bootstrap-admission.json').read_bytes(), b'{}')
        for name in ('inputs.json', 'admission.json'):
            self.assertFalse((self.root / name).exists())

    def test_stale_bootstrap_and_wrong_scope_type_or_independent_digest(self):
        request = self.request()
        raw = HOST.canonical(request)
        self.root.mkdir()
        (self.root / 'bootstrap-inputs.json').write_bytes(raw)
        receipt = self.root / 'bootstrap-admission.json'
        for decision, expected in (({'scope': 'wrong'}, None), ({'sourceInputsAccepted': 1}, None),
                                   ({'inputsSHA256': '0' * 64}, None), ({}, '0' * 64)):
            body = HOST.canonical({'scope': 'cargo-c-host-bootstrap-only', 'inputsSHA256': digest(raw),
                                   'sourceInputsAccepted': True, **decision})
            with self.subTest(change=decision), patch.object(HOST, 'read', side_effect=[raw, body]):
                with self.assertRaisesRegex(ValueError, 'admission'):
                    HOST.admitted(self.root, request, expected or digest(body))
        self.assertFalse(receipt.exists())
        with self.assertRaisesRegex(ValueError, 'runner inputs'):
            HOST.admitted(self.root, dict(request, changed=True), '0' * 64)
        self.popen.assert_not_called()

    def inert_invocation(self, req):
        # Exercise child handling with no actual receipt, SDK or subprocess.
        # Even the simulated zero exit must not publish after a provider change.
        self.root.mkdir(exist_ok=True)
        with (patch.object(HOST, 'bound_runner', return_value=self.root),
              patch.object(HOST, 'snapshot', side_effect=[req, dict(req, changed=True)]),
              patch.object(HOST, 'check_layout'), patch.object(HOST, 'admitted')):
            return HOST.build(self.work, self.bundle / 'inert.json', 'invalid fixture digest')

    def test_missing_receipt_blocks_process_even_with_initial_provider_snapshot(self):
        self.root.mkdir()
        with (patch.object(HOST, 'bound_runner', return_value=self.root),
              patch.object(HOST, 'snapshot', return_value=self.request()),
              patch.object(HOST, 'check_layout'), self.assertRaises(FileNotFoundError)):
            HOST.build(self.work, self.bundle / 'inert.json', 'invalid fixture digest')
        self.assertFalse((self.root / 'host-target').exists())
        self.popen.assert_not_called()

    def test_exact_host_argv_and_environment_without_inheritance(self):
        req = self.request()
        child = Mock(pid=7801)
        child.wait.return_value = 0
        self.popen.side_effect = None
        self.popen.return_value = child
        with (patch.object(os, 'killpg', side_effect=ProcessLookupError),
              self.assertRaisesRegex(ValueError, 'provider changed')):
            self.inert_invocation(req)
        self.assertFalse((self.root / 'cargo-c-build.json').exists())
        self.assertFalse((self.root / 'cargo-c-install').exists())
        argv = self.popen.call_args.args[0]
        env = self.popen.call_args.kwargs['env']
        self.assertEqual(argv[:9], ['/usr/bin/sandbox-exec', '-D', 'SOURCE=' + req['sourceDirectory'],
                                    '-D', 'VENDOR=' + str(self.root / 'vendor'),
                                    '-D', 'TOOLCHAIN=' + req['toolchainRoot'], '-p', HOST.E.DOVI_SANDBOX_PROFILE])
        self.assertEqual(argv[9:], [req['toolchainRoot'] + '/bin/cargo', 'build', '--frozen', '--offline',
                                     '--release', '--features=vendored-openssl', '--bin=cargo-cinstall', '-j1',
                                     '--manifest-path=' + req['sourceDirectory'] + '/Cargo.toml',
                                     '--target-dir=' + str(self.root / 'host-target'), '-vv'])
        self.assertIn('(deny network*)', argv[8])
        self.assertTrue(self.popen.call_args.kwargs['start_new_session'])
        self.assertEqual(self.popen.call_args.kwargs['cwd'], req['sourceDirectory'])
        self.assertEqual(env['PATH'], req['toolchainRoot'] + '/bin:/usr/bin:/bin')
        self.assertEqual(env['CARGO_NET_OFFLINE'], 'true')
        self.assertEqual(env['PKG_CONFIG'], '/usr/bin/false')
        self.assertEqual(env['CFLAGS'], "--target=arm64-apple-macos12.0 -isysroot '/SDKs/with space/MacOSX.sdk'")
        self.assertEqual(env['CARGO_ENCODED_RUSTFLAGS'].split('\x1f')[-1], '-Clink-arg=' + env['SDKROOT'])
        self.assertFalse({'HOME', 'SSH_AUTH_SOCK', 'RUSTFLAGS', 'HTTP_PROXY'} & set(env))
        child.wait.assert_any_call(timeout=600)

    def test_command_substitution_rejected_before_spawn(self):
        for key, value in [('executionTimeoutSeconds', True), ('executionCommand', ['/bin/false']),
                           ('environment', {'CARGO_NET_OFFLINE': 'false'}), ('sourceDirectory', '/')]:
            with self.subTest(field=key), self.assertRaisesRegex(ValueError, 'command changed'):
                self.inert_invocation({**self.request(), key: value})
        self.popen.assert_not_called()

    def test_timeout_failure_and_surviving_worker_yield_no_receipt(self):
        self.popen.side_effect = None
        for status, survivor in ((subprocess.TimeoutExpired('fixture', 600), False), (1, False), (0, True)):
            child = Mock(pid=7801)
            child.wait.side_effect = [status, 0]
            self.popen.return_value = child
            with self.subTest(status=status), patch.object(os, 'killpg', side_effect=None if survivor else ProcessLookupError) as kill:
                with self.assertRaises((ValueError, subprocess.TimeoutExpired)):
                    self.inert_invocation(self.request())
                kill.assert_called_once_with(child.pid, HOST.signal.SIGKILL)
            self.assertFalse((self.root / 'cargo-c-build.json').exists())
            (self.root / 'host-target').rmdir()

    def test_no_prior_executable_or_unexpected_output(self):
        self.fixture()
        HOST.prepare(self.work, self.bundle)
        HOST.check_layout(self.root)
        target = self.root / 'host-target'
        release = target / 'release'
        release.mkdir(parents=True)
        with self.assertRaisesRegex(ValueError, 'previous output'):
            HOST.check_layout(self.root)
        binary = release / 'cargo-cinstall'
        binary.symlink_to(SCRIPT)
        with self.assertRaises(ValueError):
            HOST.compiled_binary(target)
        binary.unlink()
        binary.write_bytes(b'not a Mach-O executable' * 2)
        binary.chmod(0o755)
        with self.assertRaisesRegex(ValueError, 'Mach-O'):
            HOST.compiled_binary(target)
        self.popen.assert_not_called()


if __name__ == '__main__':
    unittest.main()
