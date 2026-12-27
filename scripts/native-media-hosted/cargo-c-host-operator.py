#!/usr/bin/env python3
"""Offline cargo-c host bootstrap for a clean, isolated Apple candidate runner.

Run this file from the reviewed recipe with python3 -IBS. prepare WORK BUNDLE
stages only sources in an existing real WORK/dist. plan WORK PROVIDERS writes
the canonical bootstrap request. PROVIDERS is a JSON object of absolute paths
(toolchainRoot, appleTools and hostNativeTools keyed by tool, and sdks keyed by
SDK with selectedRoot and nativeLibraries). build WORK PROVIDERS RECEIPT_SHA256
requires the independent receipt in dist/dovi-inputs and its digest from the
review channel. Neither step creates an admission. The resulting inputs-payload
requires separate review and binding before the library build can consume it.
"""
import argparse
import base64
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import shlex
import signal
import stat
import struct
import subprocess
import sys
import tarfile
from types import SimpleNamespace


SCRIPT = Path(__file__).absolute()
HERE = SCRIPT.parent
MIB = 1024 ** 2


def inventory(path):
    if path.resolve(strict=True) != path or not path.is_file():
        raise ValueError('real recipe input required')
    name = 'scripts/native-media-hosted/' + path.name
    manifest = HERE / 'inputs.sha256'
    if manifest.resolve(strict=True) != manifest or not manifest.is_file():
        raise ValueError('real recipe inventory required')
    rows = [row.split('  ') for row in manifest.read_text().splitlines()]
    if [row for row in rows if row[-1] == name] != [[hashlib.sha256(path.read_bytes()).hexdigest(), name]]:
        raise ValueError('recipe input not pinned: ' + name)


# Only import the recipe sibling. Never load a path from WORK or the source bundle.
inventory(HERE / 'evidence.py')
inventory(HERE / 'dovi-source-policy.json')
E = SimpleNamespace(**runpy.run_path(str(HERE / 'evidence.py')))
need, sha, read = E.dv_need, E.dv_hash, E._crypto_read_regular
POLICY_BODY = read(HERE / 'dovi-source-policy.json', MIB)
need(sha(POLICY_BODY) == E.DOVI_POLICY_SHA, 'recipe policy identity')
POLICY = E.dv_json(POLICY_BODY)
HOST_NAME = 'cargo-c-' + POLICY['cargoCVersion']
CAPTURES = (HOST_NAME + '.crate', 'cargo-c-Cargo.lock', 'vendor-index.json', 'vendor-crates.tar')
STD_LOCK = 'lib/rustlib/src/rust/library/Cargo.lock'
TOOLCHAIN = {
    'bin/rustc': 'caa545e7a0443d8c3a58e2f8cc0dbb3aac00a9e157b722da01c633271fe45687',
    'bin/cargo': '15d061d140be9e57ee7768d7897c473d4d7488c2b7f52f849953b9e58ab88080',
    'lib/rustlib/multirust-channel-manifest.toml': 'f94158eb7d97e7ba5ea73e500c46ea48268aeb12d2cc28a40566a004b85861a8',
    STD_LOCK: E.DOVI_STD_LOCK_SHA,
}


def canonical(value):
    return json.dumps(value, sort_keys=True, separators=(',', ':'), allow_nan=False).encode()


def real(path):
    E.dv_path(str(path), True)
    need(path.resolve(strict=True) == path and path.is_dir(), 'real directory required')
    return path


def root_for(work):
    real(work)
    workspace = Path(E.LOCAL_PROVIDER_REGISTRY).parents[1]
    need(not workspace.exists() or work.is_relative_to(workspace), 'workspace boundary')
    return real(work / 'dist') / 'dovi-inputs'


def clean_cargo(source):
    for parent in (source, *source.parents):
        cargo = parent / '.cargo'
        need(not cargo.is_symlink() and not any(os.path.lexists(cargo / name)
             for name in ('config', 'config.toml')), 'ambient Cargo configuration')


def write(path, body, mode=0o644):
    # All parents are within a fresh private tree. Never reuse an existing file.
    if not path.parent.is_dir():
        ancestor = next(parent for parent in path.parents if os.path.lexists(parent))
        real(ancestor)
        path.parent.mkdir(mode=0o700, parents=True)
    real(path.parent)
    with path.open('xb') as out:
        out.write(body)
        os.fchmod(out.fileno(), mode)


def config(root):
    return ("[net]\noffline = true\n[source.crates-io]\nreplace-with = 'vortx-vendor'\n"
            "[source.vortx-vendor]\ndirectory = " + json.dumps(str(root / 'vendor')) + "\n").encode()


def ledger(root, *, internal_links=False):
    """Match the installed helper's sorted, mode-sensitive nodes, including directories."""
    rows = []

    def visit(parent):
        for path in parent.iterdir():
            need(len(rows) < 100000, 'provider node bound')
            info = path.lstat()
            rel = path.relative_to(root).as_posix()
            E.dv_path(rel)
            row = dict(path=rel, mode=stat.S_IMODE(info.st_mode))
            rows.append(row)
            if stat.S_ISDIR(info.st_mode):
                row.update(type='directory')
                visit(path)
            elif stat.S_ISLNK(info.st_mode):
                need(internal_links and path.resolve(strict=True).is_relative_to(root), 'provider link')
                row.update(type='symlink', target=os.readlink(path))
            else:
                need(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_size <= 1024 * MIB,
                     'provider must be one bounded regular file')
                with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW), 'rb') as stream:
                    identity = E._crypto_identity(info)
                    need(E._crypto_identity(os.fstat(stream.fileno())) == identity, 'provider replaced')
                    digest = hashlib.file_digest(stream, 'sha256').hexdigest()
                    need(E._crypto_identity(os.fstat(stream.fileno())) == identity ==
                         E._crypto_identity(path.lstat()), 'provider changed')
                row.update(type='file', bytes=info.st_size, sha256=digest)
    visit(real(root))
    return sorted(rows, key=lambda item: item['path'])


def registry(index, locks):
    expected = {}
    for lock in locks:
        for key, checksum in E.dv_lock(lock).items():
            need(expected.setdefault(key, checksum) == checksum, 'conflicting locks')
    rows = E.dv_json(index)
    need(type(rows) is list and len(rows) == len(expected) > 0, 'registry union')
    paths = set()
    for item in rows:
        need(type(item) is dict and set(item) == {'name', 'version', 'path', 'checksum',
             'sha256', 'bytes', 'checksumFile'}, 'registry row')
        name, version = item['name'], item['version']
        need((name, version) in expected and expected.pop((name, version)) == item['sha256'] == item['checksum']
             and item['path'] == f'crates/{name}-{version}.crate' and item['path'] not in paths
             and type(item['bytes']) is int and 0 < item['bytes'] <= 64 * MIB, 'locked registry identity')
        paths.add(item['path'])
    return rows


def sources(captures, mapping, library, std):
    host = captures[HOST_NAME + '.crate']
    lock = captures['cargo-c-Cargo.lock']
    need(sha(mapping) == E.DOVI_MAP_SHA and sha(library) == E.DOVI_LIBRARY_LOCK_SHA
         and sha(std) == E.DOVI_STD_LOCK_SHA and sha(lock) == E.DOVI_CARGO_C_LOCK_SHA
         and len(host) == POLICY['cargoCSourceBytes'] and sha(host) == E.DOVI_CARGO_C_SHA,
         'source, map or lock identity')
    files = E.dv_crate_files(host, 'cargo-c', POLICY['cargoCVersion'])
    need(files['Cargo.lock'] == lock and
         E.dv_json(files['.cargo_vcs_info.json'])['git']['sha1'] == E.DOVI_CARGO_C_COMMIT,
         'packaged lock or provenance')
    expected = {item['path']: item for item in POLICY['cargoCSourceMembers']}
    need(set(files) == set(expected) and all(
        expected[name] == dict(path=name, sha256=sha(raw), bytes=len(raw), mode=0o644)
        for name, raw in files.items()), 'host source members')
    return files, registry(captures['vendor-index.json'], (library, std, lock))


def vendor_files(root, archive, rows):
    """Decode only authenticated crate bytes. Never extract tar paths or links directly."""
    pending = {item['path']: item for item in rows}
    with tarfile.open(fileobj=io.BytesIO(archive), mode='r:') as capture:
        for entry in capture:
            need(entry.type == tarfile.REGTYPE and not entry.pax_headers and entry.name in pending,
                 'unexpected or repeated vendor member')
            item = pending.pop(entry.name)
            need(entry.size == item['bytes'], 'vendor size')
            body = capture.extractfile(entry).read(entry.size + 1)
            need(sha(body) == item['checksum'], 'vendor archive identity')
            files = E.dv_crate_files(body, item['name'], item['version'])
            prefix = item['name'] + '-' + item['version']
            # Preserve executable build scripts without importing special mode bits.
            with tarfile.open(fileobj=io.BytesIO(body), mode='r:gz') as package:
                executable = {m.name for m in package if m.isfile() and m.mode & 0o111}
            for name, raw in files.items():
                need(name != '.' and name != '.cargo-checksum.json', 'invalid vendor source name')
                write(root / prefix / name, raw, 0o755 if prefix + '/' + name in executable else 0o644)
            check = E.dv_inline(item['checksumFile'], [0], 4 * MIB)
            need(item['checksumFile']['path'] == 'vendor/' + prefix + '/.cargo-checksum.json'
                 and E.dv_json(check) == {'package': item['checksum'],
                 'files': {name: sha(raw) for name, raw in files.items()}}, 'vendor checksum manifest')
            write(root / prefix / '.cargo-checksum.json', check)
        need(not pending and len(archive) - capture.offset >= 1024 and
             not any(archive[capture.offset:]), 'incomplete or trailing vendor capture')


def verify_staged(root, files, captures, rows):
    clean_cargo(root / 'host-source' / HOST_NAME)
    need(read(root / 'host-cargo-home/config.toml', MIB) == config(root), 'offline Cargo configuration')
    need(read(root / SCRIPT.name, MIB) == read(SCRIPT, MIB), 'staged operator changed')
    host = ledger(root / 'host-source')
    expected = {HOST_NAME + '/' + name: sha(raw) for name, raw in files.items()}
    need({item['path']: item['sha256'] for item in host if item['type'] == 'file'} == expected and
         all(item['mode'] == 0o644 for item in host if item['type'] == 'file'), 'staged host sources')
    vendor = ledger(root / 'vendor')
    for nodes in (host, vendor):
        dirs = {str(parent) for row in nodes if row['type'] == 'file'
                for parent in Path(row['path']).parents if str(parent) != '.'}
        need(dirs == {row['path'] for row in nodes if row['type'] == 'directory'}, 'extra staged directory')
    E.dv_vendor_binding(captures['vendor-crates.tar'], rows, {'vendorNodes': vendor})
    return host, vendor


def captured(root):
    return {name: read(root / name, 128 * MIB if name == 'vendor-crates.tar' else 64 * MIB)
            for name in CAPTURES}


def prepare(work, bundle):
    root = root_for(work)
    real(bundle)
    clean_cargo(root / 'host-source' / HOST_NAME)
    need(not os.path.lexists(root), 'fresh input root required')
    captures = captured(bundle)
    files, rows = sources(captures, read(bundle / 'source-map.json', MIB),
                          read(bundle / 'library-Cargo.lock', MIB), read(bundle / 'std-Cargo.lock', MIB))
    # Failure leaves an unapproved tree. A new attempt needs a clean root.
    root.mkdir(mode=0o700)
    for name, body in captures.items():
        write(root / name, body)
    write(root / SCRIPT.name, read(SCRIPT, MIB))
    write(root / 'host-cargo-home/config.toml', config(root))
    for name, body in files.items():
        write(root / 'host-source' / HOST_NAME / name, body)
    vendor_files(root / 'vendor', captures['vendor-crates.tar'], rows)
    need(captured(root) == captures, 'staged captures differ')
    _, vendor = verify_staged(root, files, captures, rows)
    return {'archives': len(rows), 'vendorFiles': sum(item['type'] == 'file' for item in vendor),
            'hostFiles': len(files), 'sourceOnly': True}


def bound_runner(work):
    # The proposed replacement remains deliberately inert under the old recipe.
    need(sha(read(SCRIPT, MIB)) == E.DOVI_BOOTSTRAP_OPERATOR_SHA == POLICY['bootstrapOperatorSHA256'],
         'operator is not the reviewed identity')
    for recipe in (SCRIPT, HERE / 'evidence.py', HERE / 'dovi-source-policy.json'):
        inventory(recipe)
    need(sys.platform == 'darwin' and os.uname().machine == 'arm64'
         and work == HERE.parents[1] / '_native-mpvkit', 'dedicated Apple runner root')
    need(not E._local_provider_mode('apple', work), 'hosted runner only')
    real(work / '.git')
    need(all(sha(read(work / name, MIB)) == digest for name, digest in E.DOVI_INSTALLED_HELPERS.items()),
         'installed helper identities')
    return real(root_for(work))


def executable(path):
    need(path.resolve(strict=True) == path and path.is_file() and os.access(path, os.X_OK),
         'real executable provider')
    return dict(path=str(path), sha256=sha(read(path, 1024 * MIB)))


def sdk_providers(spec):
    need(type(spec) is dict and set(spec) == {row[3] for row in E.DOVI_MATRIX}, 'five Apple SDKs')
    sdks, bodies = {}, {}
    for name, selection in spec.items():
        need(set(selection) == {'selectedRoot', 'nativeLibraries'}, 'SDK declaration')
        selected = E.dv_path(selection['selectedRoot'], True)
        resolved = real(selected.resolve(strict=True))
        libraries = selection['nativeLibraries']
        need(type(libraries) is dict and '-lSystem' in libraries and
             set(libraries) <= {'-lSystem', '-liconv', '-lm', '-lc'}, 'SDK library set')
        files, bodies[name] = [], {}
        for rel in sorted({'SDKSettings.json', 'usr/lib/libSystem.tbd', *libraries.values()}):
            E.dv_path(rel)
            need(rel == 'SDKSettings.json' or rel.startswith('usr/lib/') and rel.endswith('.tbd'), 'SDK stub')
            physical = resolved / rel
            if physical.is_symlink():
                need(rel == 'usr/lib/libSystem.tbd' and os.readlink(physical) == 'libSystem.B.tbd'
                     and physical.lstat().st_nlink == 1, 'SDK stub alias')
                physical = physical.with_name('libSystem.B.tbd')
            raw = read(physical, 4 * MIB)
            files.append(dict(path=rel, bytes=len(raw), sha256=sha(raw)))
            bodies[name][rel] = dict(path='sdk/' + name + '/' + rel, bytes=len(raw),
                                     sha256=sha(raw), bodyBase64=base64.b64encode(raw).decode())
            if rel == 'SDKSettings.json':
                version = str(E.dv_json(raw)['Version'])
        sdks[name] = dict(selectedRoot=str(selected), resolvedRoot=str(resolved), version=version,
                          nativeLibraries=libraries, files=files)
    return E.dv_sdk({'sdks': sdks}, bodies, [0])


def providers(spec, work):
    need(type(spec) is dict and set(spec) == {'toolchainRoot', 'appleTools', 'hostNativeTools', 'sdks'},
         'fixed provider declaration')
    tool = real(E.dv_path(spec['toolchainRoot'], True))
    need(tool.name == POLICY['selectedHostToolchain'] and ':' not in str(tool)
         and not tool.is_relative_to(work) and not work.is_relative_to(tool), 'separate pinned nightly root')
    for rel, digest in TOOLCHAIN.items():
        need(sha(read(tool / rel, 1024 * MIB)) == digest, 'pinned toolchain input')
    for name in ('cargo', 'rustc', 'rustdoc'):
        executable(tool / 'bin' / name)
    pins = dict(toolchainRoot=str(tool), toolchainNodes=ledger(tool, internal_links=True),
                sandboxExec=executable(Path('/usr/bin/sandbox-exec')), sdks=sdk_providers(spec['sdks']))
    for group, keys in [('appleTools', {'ar', 'clang'}),
                        ('hostNativeTools', {'clangxx', 'cmake', 'make', 'perl', 'ranlib'})]:
        need(type(spec[group]) is dict and set(spec[group]) == keys, 'host tool set')
        pins[group] = {key: executable(E.dv_path(value, True)) for key, value in spec[group].items()}
        need(all(not Path(item['path']).is_relative_to(work) for item in pins[group].values()),
             'native tools outside WORK')
    need(all(not Path(item['resolvedRoot']).is_relative_to(work) and
             not Path(item['selectedRoot']).is_relative_to(work) for item in pins['sdks'].values()),
         'SDKs outside WORK')
    E.dovi_library_bindings(work, dict(pins, vendorRoot=str(work / 'dist/dovi-inputs/vendor'),
                                     cargoCRoot=str(work / 'dist/dovi-inputs/cargo-c-install')))
    return pins


def command(root, pins):
    tool = Path(pins['toolchainRoot'])
    source, target = root / 'host-source' / HOST_NAME, root / 'host-target'
    cargo = str(tool / 'bin/cargo')
    args = [cargo, 'build', '--frozen', '--offline', '--release', '--features=vendored-openssl',
            '--bin=cargo-cinstall', '-j1', '--manifest-path=' + str(source / 'Cargo.toml'),
            '--target-dir=' + str(target), '-vv']
    sandbox = ['/usr/bin/sandbox-exec', '-D', 'SOURCE=' + str(source), '-D', 'VENDOR=' + str(root / 'vendor'),
               '-D', 'TOOLCHAIN=' + str(tool), '-p', E.DOVI_SANDBOX_PROFILE]
    tools = {name: item['path'] for name, item in (pins['appleTools'] | pins['hostNativeTools']).items()}
    clang, sdk = tools['clang'], pins['sdks']['macosx']['selectedRoot']
    flags = shlex.join(['--target=arm64-apple-macos12.0', '-isysroot', sdk])
    env = dict(PATH=str(tool / 'bin') + ':/usr/bin:/bin', LC_ALL='C', CARGO_HOME=str(root / 'host-cargo-home'),
               CARGO_TARGET_DIR=str(target), CARGO=cargo, RUSTC=str(tool / 'bin/rustc'), RUSTDOC=str(tool / 'bin/rustdoc'),
               CARGO_NET_OFFLINE='true', CARGO_BUILD_JOBS='1', CARGO_INCREMENTAL='0',
               CARGO_PROFILE_RELEASE_CODEGEN_UNITS='1', CARGO_PROFILE_RELEASE_PANIC='abort',
               CARGO_ENCODED_RUSTFLAGS='\x1f'.join(['-Zthreads=1', '-Ccodegen-units=1', '-Clinker=' + clang,
                                                  '-Clink-arg=-isysroot', '-Clink-arg=' + sdk]),
               CARGO_TARGET_AARCH64_APPLE_DARWIN_LINKER=clang, NUM_JOBS='1', MAKEFLAGS='-j1',
               CMAKE_BUILD_PARALLEL_LEVEL='1', SDKROOT=sdk, MACOSX_DEPLOYMENT_TARGET='12.0',
               CC=clang, CXX=tools['clangxx'], AR=tools['ar'], RANLIB=tools['ranlib'],
               CFLAGS=flags, CPPFLAGS=flags, CXXFLAGS=flags, ASMFLAGS=flags,
               CMAKE=tools['cmake'], MAKE=tools['make'], PERL=tools['perl'], PKG_CONFIG='/usr/bin/false',
               PKG_CONFIG_LIBDIR='', PKG_CONFIG_PATH='', DYLD_LIBRARY_PATH=str(tool / 'lib'))
    return dict(sourceDirectory=str(source), command=args, executionCommand=sandbox + args, environment=env,
                executionTimeoutSeconds=600, sandboxProfileSHA256=sha(E.DOVI_SANDBOX_PROFILE.encode()))


def verify_library(library, blobs):
    """Require only mapped files and their parent directories, without invoking Git."""
    pending = {item['path']: item for item in blobs}
    need(len(pending) == len(blobs) > 0, 'duplicate or empty library map')
    directories = {parent.as_posix() for name in pending for parent in Path(name).parents}
    metadata = real(library / '.git')

    def visit(directory):
        # iterdir propagates directory read errors. Only the real hosted root's
        # .git directory is metadata, never nested .git entries or linked paths.
        for path in real(directory).iterdir():
            if path == metadata:
                continue
            rel = path.relative_to(library).as_posix()
            mode = path.lstat().st_mode
            if stat.S_ISDIR(mode):
                need(rel in directories, 'extra library directory')
                visit(path)
                continue
            item = pending.pop(rel, None)
            need(item is not None and stat.S_ISREG(mode) and not mode & 0o111,
                 'unexpected or unsafe library entry')
            body = read(path, item['size'])
            header = b'blob ' + str(len(body)).encode() + bytes([0])
            need(len(body) == item['size'] and hashlib.sha1(header + body).hexdigest() == item['sha'],
                 'official library body')

    visit(library)
    need(not pending, 'incomplete library source tree')


def snapshot(work, spec_path, *, after=False):
    root = bound_runner(work)
    spec = read(spec_path, MIB)
    pins = providers(E.dv_json(spec), work)
    library = real(work / 'dist' / E.DOVI_SOURCE_ROOT)
    clean_cargo(library)
    mapping = read(work / 'Sources/BuildScripts/dovi-source-map.json', MIB)
    captures = captured(root)
    files, rows = sources(captures, mapping, read(library / 'dolby_vision/Cargo.lock', MIB),
                          read(Path(pins['toolchainRoot']) / STD_LOCK, MIB))
    verify_library(library, E.dv_json(mapping)['blobs'])
    host, vendor = verify_staged(root, files, captures, rows)
    allowed = {'config.toml'}
    if after:
        allowed |= {'.package-cache', '.package-cache-mutate', '.global-cache'}
    need(all(item['type'] == 'file' and item['path'] in allowed for item in ledger(root / 'host-cargo-home')),
         'unexpected Cargo home content')
    pins.update(schema=1, profile=E.DOVI_SOURCE_PROFILE, sourceCommit=E.DOVI_SOURCE_COMMIT,
                cargoCCommit=E.DOVI_CARGO_C_COMMIT, vendorRoot=str(root / 'vendor'), vendorNodes=vendor,
                cargoCRoot=str(root / 'cargo-c-install'))
    return dict(pins, work=str(work), operatorSHA256=sha(read(SCRIPT, MIB)), providerSpecSHA256=sha(spec),
                recipeInventorySHA256=sha(read(HERE / 'inputs.sha256', MIB)), policySHA256=E.DOVI_POLICY_SHA,
                sourceCrateSHA256=E.DOVI_CARGO_C_SHA, packageLockSHA256=E.DOVI_CARGO_C_LOCK_SHA,
                compilerSHA256=TOOLCHAIN['bin/rustc'], libraryLockSHA256=E.DOVI_LIBRARY_LOCK_SHA,
                sourceMapSHA256=sha(mapping), stdLockSHA256=E.DOVI_STD_LOCK_SHA, hostSourceNodes=host,
                vendorIndexSHA256=sha(captures['vendor-index.json']), vendorCaptureSHA256=sha(captures['vendor-crates.tar']),
                cargoConfigSHA256=sha(config(root)), **command(root, pins))


def check_layout(root, extra=()):
    expected = {*CAPTURES, SCRIPT.name, 'host-source', 'host-cargo-home', 'vendor', *extra}
    need({path.name for path in real(root).iterdir()} == expected, 'unexpected input or previous output')


def plan(work, spec):
    root = bound_runner(work)
    check_layout(root)
    body = canonical(snapshot(work, spec))
    need(len(body) <= 64 * MIB, 'bootstrap receipt size')
    write(root / 'bootstrap-inputs.json', body)
    return {'bootstrapInputsSHA256': sha(body)}


def admitted(root, request, receipt_sha):
    body = read(root / 'bootstrap-inputs.json', 64 * MIB)
    need(body == canonical(request), 'runner inputs differ from bootstrap request')
    receipt = read(root / 'bootstrap-admission.json', MIB)
    decision = E.dv_json(receipt)
    need(sha(receipt) == receipt_sha and type(decision) is dict
         and decision.get('scope') == 'cargo-c-host-bootstrap-only'
         and decision.get('inputsSHA256') == sha(body) and decision.get('sourceInputsAccepted') is True,
         'independent bootstrap admission required')
    return dict(bootstrapInputsSHA256=sha(body), bootstrapAdmissionSHA256=sha(receipt))


def compiled_binary(target):
    release = real(real(target) / 'release')
    path = release / 'cargo-cinstall'
    info = path.lstat()
    need(stat.S_ISREG(info.st_mode) and info.st_mode & 0o111 and 32 <= info.st_size <= 512 * MIB,
         'fresh executable host output')
    # Cargo may hardlink its final output to one hashed artefact in release/deps.
    if info.st_nlink != 1:
        deps = real(release / 'deps')
        need(info.st_nlink == 2 and any(not other.is_symlink() and path.samefile(other)
             for other in deps.glob('cargo_cinstall-*')), 'external host output alias')
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW), 'rb') as stream:
        body = stream.read(info.st_size + 1)
        need(E._crypto_identity(info) == E._crypto_identity(os.fstat(stream.fileno()))
             == E._crypto_identity(path.lstat()) and len(body) == info.st_size, 'host output changed')
    magic, cpu, subtype, kind, count, size = struct.unpack_from('<6I', body)
    need((magic, cpu, subtype, kind) == (0xfeedfacf, 0x0100000c, 0, 2) and
         0 < count <= 8192 and 8 * count <= size < len(body) - 32, 'arm64 Mach-O executable')
    return body


def build(work, spec, receipt_sha):
    root = bound_runner(work)
    extra = {'bootstrap-inputs.json', 'bootstrap-admission.json'}
    check_layout(root, extra)
    request = snapshot(work, spec)
    binding = admitted(root, request, receipt_sha)
    check_layout(root, extra)
    invocation = command(root, request)
    need(all(E.dv_equal(request[k], v) for k, v in invocation.items()), 'host command changed')
    (root / 'host-target').mkdir(mode=0o700)
    # No inherited environment, shell, network fallback or ambient output stream.
    child = subprocess.Popen(request['executionCommand'], cwd=request['sourceDirectory'],
                             env=request['environment'], start_new_session=True,
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        status = child.wait(timeout=600)
    finally:
        # A successful parent with surviving workers is not a settled build.
        try:
            os.killpg(child.pid, signal.SIGKILL)
        except ProcessLookupError:
            child.wait(timeout=10)
        else:
            child.wait(timeout=10)
            raise ValueError('host process group did not settle')
    need(status == 0, 'host compilation failed')
    check_layout(root, extra | {'host-target'})
    observed = snapshot(work, spec, after=True)
    need(binding == admitted(root, observed, receipt_sha) and E.dv_equal(request, observed),
         'host provider changed during build')
    binary = compiled_binary(root / 'host-target')
    install = root / 'cargo-c-install'
    install.mkdir(mode=0o700)
    write(install / 'bin/cargo-cinstall', binary, 0o755)
    nodes = ledger(install)
    need(len(nodes) == 2 and nodes[-1]['path'] == 'bin/cargo-cinstall' and
         nodes[-1]['sha256'] == sha(binary), 'installed host bytes')
    fields = ('schema', 'operatorSHA256', 'sourceCrateSHA256', 'packageLockSHA256', 'compilerSHA256',
              'vendorIndexSHA256', 'vendorCaptureSHA256', *command(root, request))
    record = {key: request[key] for key in fields}
    record.update(binding, cargoCinstallSHA256=sha(binary), compiled=True,
                  downloadedExecutable=False, globallyInstalled=False)
    write(root / 'cargo-c-build.json', canonical(record))
    fields = ('schema', 'profile', 'sourceCommit', 'cargoCCommit', 'toolchainRoot', 'toolchainNodes',
              'appleTools', 'hostNativeTools', 'sdks', 'sandboxExec', 'vendorRoot', 'vendorNodes', 'cargoCRoot')
    payload = {key: request[key] for key in fields}
    payload.update(cargoCNodes=nodes, hostToolBuildSHA256=sha(canonical(record)))
    write(root / 'inputs-payload.json', canonical(payload))
    return {'inputsPayloadSHA256': sha(canonical(payload))}


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest='mode', required=True)
    for action in ('prepare', 'plan', 'build'):
        mode = modes.add_parser(action)
        mode.add_argument('work', type=Path)
        mode.add_argument('input', type=Path)
        if action == 'build':
            mode.add_argument('receipt_sha256')
    args = parser.parse_args()
    need(sys.flags.isolated and sys.flags.no_site and sys.dont_write_bytecode, 'use python3 -IBS')
    if args.mode == 'prepare':
        result = prepare(args.work, args.input)
    elif args.mode == 'plan':
        result = plan(args.work, args.input)
    else:
        result = build(args.work, args.input, args.receipt_sha256)
    print(json.dumps(result, sort_keys=True))
