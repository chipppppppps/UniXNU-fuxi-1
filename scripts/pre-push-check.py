#!/usr/bin/env python3
"""Fast local pre-push gate for UniXNU-fuxi to catch avoidable CI failures before pushing.

Checks:
  1. board.toml / profile.toml / manifests sanity (kernel_args < 1000 B, text_fixups, unixnu partition guard)
  2. Real sequential XNU patch application (all patches from `unixnu release --check --no-deps` against local xnu feed)
  3. Python scripts syntax (`py_compile`) + AST undefined-name / missing-import & known-CI-pitfall scanner
  4. Device tree compilation (`dtc` on dts/fuxi.dts)
  5. Host C/C++ ASan/UBSan unit tests (Audio HAL math + Wi-Fi state machine + Wi-Fi protocol)
  6. Cross-archive symbol hygiene & build script file references
  7. Porting record check (`porting-record.py check`)
"""
import argparse
import ast
import builtins
import json
import os
from pathlib import Path
import plistlib
import py_compile
import re
import shutil
import subprocess
import sys
import tempfile
import time
import tomllib

DEVICE = Path(__file__).resolve().parents[1]
DEFAULT_UNIXNU = DEVICE.parent / 'UniXNU'


class CheckFailure(RuntimeError):
    pass


def step(title):
    print(f'\n==> {title}')


def run_cmd(cmd, cwd=None, capture=True):
    res = subprocess.run(cmd, cwd=cwd, text=True, capture_output=capture)
    if res.returncode != 0:
        out = ''
        if capture:
            out = (res.stdout or '') + (res.stderr or '')
        raise CheckFailure(f'Command failed ({res.returncode}): {" ".join(map(str, cmd))}\n{out[-3000:]}')
    return res.stdout if capture else ''


def check_configs():
    step('1. Configs, boot-args budget & firmware manifests')
    board = tomllib.loads((DEVICE / 'board.toml').read_text())
    profile = tomllib.loads((DEVICE / 'os-profiles/ios-27.0.1-24A446-v57ap/profile.toml').read_text())
    tomllib.loads((DEVICE / 'feeds.toml').read_text())

    size_mib = board['payload'].get('size_mib', 0)
    if not isinstance(size_mib, int) or size_mib < 64 or size_mib > 185:
        raise CheckFailure(
            f'board.toml [payload].size_mib={size_mib} must be in 64..185 '
            '(boot_a/boot_b is 192 MiB and UEFI+header add ~3 MiB)'
        )

    kernel_args = board['payload']['kernel_args']
    cmdline = ' '.join(kernel_args)
    if len(cmdline) >= 1000:
        raise CheckFailure(f'board.toml kernel_args too long: {len(cmdline)} bytes (limit < 1000)')
    if 'vermeer-root-partition=unixnu' not in kernel_args:
        raise CheckFailure('board.toml missing vermeer-root-partition=unixnu (safety guard against Android userdata)')
    if board.get('userdata', {}).get('first_lba', 0) < 87630592:
        raise CheckFailure('board.toml [userdata].first_lba overlaps Android userdata (< 87630592)')

    fixup_re = re.compile(r'^[A-Za-z0-9._-]+,[0-9a-fA-F]+,[0-9a-fA-F]{8},[0-9a-fA-F]{8}$')
    for fx in board['payload'].get('text_fixups', []):
        if not fixup_re.fullmatch(fx):
            raise CheckFailure(f'Malformed text_fixup in board.toml: {fx!r}')

    for item in board['kernel'].get('archives', []):
        if item.startswith('device:'):
            rel = item.split(':', 1)[1].split()[0]
            if not (DEVICE / rel).is_file():
                raise CheckFailure(f'Missing device archive script in board.toml: {rel}')

    for mf in sorted((DEVICE / 'firmware').glob('*/manifest.json')):
        data = json.loads(mf.read_text())
        if not data.get('files'):
            raise CheckFailure(f'Empty firmware manifest: {mf}')
        for name, entry in data['files'].items():
            if not re.fullmatch(r'[0-9a-f]{64}', entry.get('sha256', '')) or entry.get('bytes', 0) <= 0:
                raise CheckFailure(f'Invalid manifest entry {name} in {mf}')

    if profile.get('adt', {}).get('product', {}).get('audio', {}).get('u32', {}).get('acoustic-id') != 8023:
        raise CheckFailure('profile.toml must set [adt.product.audio.u32] acoustic-id = 8023 (only AID8023 exists in V57AP 24A446 Tunings)')
    if profile.get('adt', {}).get('product', {}).get('haptics', {}).get('u32', {}).get('closed-loop') != 1:
        raise CheckFailure('profile.toml must set [adt.product.haptics.u32] closed-loop = 1 for CoreHaptics/Actuator support')

    hal_plist_path = DEVICE / 'hal/Info.plist'
    hal_src_path = DEVICE / 'hal/ShengAudioPlugIn.c'
    if not hal_plist_path.is_file() or not hal_src_path.is_file():
        raise CheckFailure('Missing hal/Info.plist or hal/ShengAudioPlugIn.c')
    hal_plist = plistlib.loads(hal_plist_path.read_bytes())
    hal_src = hal_src_path.read_text()
    factories = hal_plist.get('CFPlugInFactories', {})
    if len(factories) != 1:
        raise CheckFailure('hal/Info.plist must declare exactly one CFPlugInFactories entry')
    fac_uuid, fac_sym = next(iter(factories.items()))
    if hal_plist.get('CFPlugInTypes', {}).get('443ABAB8-E7B3-491A-B985-BEB9187030DB') != [fac_uuid]:
        raise CheckFailure('hal/Info.plist CFPlugInTypes does not reference CFPlugInFactories UUID')
    if f'void *{fac_sym}(' not in hal_src:
        raise CheckFailure(f'hal/ShengAudioPlugIn.c missing factory function {fac_sym}')
    if '#include <CoreAudio/AudioServerPlugIn.h>' not in hal_src:
        raise CheckFailure('hal/ShengAudioPlugIn.c must include official <CoreAudio/AudioServerPlugIn.h> (no hand-written ABI constants)')
    if 'kAudioDeviceTransportTypeBuiltIn' not in hal_src or '"Speaker"' not in hal_src or '"DigitalMic"' not in hal_src or '"Actuator"' not in hal_src:
        raise CheckFailure('hal/ShengAudioPlugIn.c must expose BuiltIn Speaker, DigitalMic, and Actuator devices for V57AP VirtualAudio routing')
    # AudioHardwareBase.h from macOS SDK omits legacy kAudioDevicePropertyDataSource* selectors under iOS target (-Werror).
    for bad_sel in ('kAudioDevicePropertyDataSource', 'kAudioDevicePropertyDataSources', 'kAudioDevicePropertyDataSourceNameForIDCFString'):
        if re.search(rf'\b{bad_sel}\b', hal_src):
            raise CheckFailure(f'hal/ShengAudioPlugIn.c uses {bad_sel} which is undeclared under iOS SDK; use local kSheng* FourCC enum')
    audio_svc_src = (DEVICE / 'package/ShengAudioService.cpp').read_text(encoding='utf-8')
    if 'AHSFirmwareReadyNotifier' not in audio_svc_src:
        raise CheckFailure('package/ShengAudioService.cpp must publish AHSFirmwareReadyNotifier for AudioToolbox HapticServerManager')

    print(f'  OK: kernel_args={len(cmdline)}/1000 B, {len(board["payload"].get("text_fixups", []))} text_fixups, manifests & HAL plist valid')


def check_patches(unixnu):
    step('2. Full XNU patch stack validation (release --check + git apply --stat + optional live apply)')
    out = run_cmd([str(unixnu / 'unixnu'), 'release', '--device', str(DEVICE), '--check', '--no-deps'], cwd=unixnu)
    patches = []
    for line in out.splitlines():
        m = re.match(r'^== patch \d+\s+(.+\.patch)\s*$', line)
        if m:
            patches.append(Path(m.group(1)))
    if not patches:
        raise CheckFailure('Could not parse patch list from unixnu release --check')

    # Validate every patch in the full stack (arch + soc + os + device) with `git apply --stat`
    # to catch corrupt patches and mismatched hunk line counts (commits b24f385, dae7bcc).
    for idx, p in enumerate(patches, 1):
        res = subprocess.run(['git', 'apply', '--stat', str(p)], cwd=DEVICE, text=True, capture_output=True)
        if res.returncode != 0:
            raise CheckFailure(f'Patch {idx:02d} failed git apply --stat: {p}\n{res.stdout}{res.stderr}')

    # If a populated local xnu checkout exists, also verify sequential `git apply` on touched files.
    xnu_repo = None
    for cand in sorted((unixnu / 'out/feeds').glob('xnu-*')):
        if subprocess.run(['git', '-C', str(cand), 'rev-parse', '--verify', 'HEAD'],
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
            xnu_repo = cand
            break

    if xnu_repo is None:
        # Even without a local xnu checkout, verify sequential `git apply` across the coupled
        # bsd/kern/kern_exec.c addon/mount patch chain synthesized from zzy-native-gpu-addon-mount + zzy-staged-system-apps.
        by_name = {p.name: p for p in patches}
        p60 = by_name.get('zzy-native-gpu-addon-mount.patch')
        p61 = by_name.get('zzy-staged-system-apps.patch')
        chain = [by_name[n] for n in (
            'zzyb-native-cryptex-os-view.patch',
            'fuxi-staged-apps-union.patch',
            'fuxi-wifi-launchd-cache.patch',
            'fuxi-audio-hal-mount.patch',
            'fuxi-bluetooth-runtime.patch',
            'fuxi-appsync-runtime.patch',
        ) if n in by_name]
        if p60 and p61 and chain:
            def _added_kern_exec_hunk0(patch_path):
                in_ke, hunk_idx, lines = False, -1, []
                for ln in patch_path.read_text(errors='replace').splitlines():
                    if ln.startswith('+++ b/'):
                        in_ke = (ln == '+++ b/bsd/kern/kern_exec.c')
                        continue
                    if not in_ke:
                        continue
                    if ln.startswith('@@ '):
                        hunk_idx += 1
                        continue
                    if hunk_idx == 0 and ln.startswith('+') and not ln.startswith('+++'):
                        lines.append(ln[1:])
                return lines

            synth = ['/* pad */'] * 8120
            synth.extend(_added_kern_exec_hunk0(p60))
            synth.extend(_added_kern_exec_hunk0(p61))
            synth.extend([
                'static int',
                'native_owner_data_prepare(proc_t p, user_addr_t scratch)',
                '{',
                '\t    (error = copyout("/private/var", request.path, 13)) ||',
                '\t    (error = copyout(device_path, spec, strlen(device_path) + 1)) ||',
                '\t    (error = copyout(payload, request.data, sizeof(payload)))) goto done;',
                '\tnative_owner_data_stage = 2;',
                '\terror = mount(p, &request, &result);',
                '\tif (error) goto done;',
                '}',
            ])
            with tempfile.TemporaryDirectory(prefix='fuxi-kern-exec-chain-') as td:
                ke = Path(td) / 'bsd/kern/kern_exec.c'
                ke.parent.mkdir(parents=True)
                ke.write_text('\n'.join(synth) + '\n')
                for p in chain:
                    res = subprocess.run(['git', 'apply', str(p)], cwd=td, text=True, capture_output=True)
                    if res.returncode != 0:
                        raise CheckFailure(
                            f'Coupled kern_exec.c patch chain failed at {p.name}:\n{res.stdout}{res.stderr}'
                        )
        print(f'  OK: all {len(patches)} XNU patches passed release --check, git apply --stat, and kern_exec.c chain apply ({len(chain)} patches)')
        return

    touched = set()
    for p in patches:
        for line in p.read_text(errors='replace').splitlines():
            if line.startswith('--- a/'):
                rel = line[6:].split('\t', 1)[0].strip()
                if rel and rel != '/dev/null':
                    touched.add(rel)

    with tempfile.TemporaryDirectory(prefix='fuxi-patch-check-') as td:
        root = Path(td)
        for rel in sorted(touched):
            res = subprocess.run(['git', '-C', str(xnu_repo), 'show', f'HEAD:{rel}'], capture_output=True)
            if res.returncode == 0:
                dst = root / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                dst.write_bytes(res.stdout)
        for idx, p in enumerate(patches, 1):
            res = subprocess.run(['git', 'apply', str(p)], cwd=root, text=True, capture_output=True)
            if res.returncode != 0:
                raise CheckFailure(
                    f'Patch {idx:02d} failed real git apply: {p}\n{res.stdout}{res.stderr}'
                )
    print(f'  OK: all {len(patches)} XNU patches applied cleanly against {xnu_repo.name} ({len(touched)} files)')


class ScopeAnalyzer(ast.NodeVisitor):
    """Minimal zero-dependency undefined-name detector for build scripts."""

    BUILTINS = set(dir(builtins)) | {'__file__', '__name__', '__doc__', '__package__', '__spec__'}

    def __init__(self, path):
        self.path = path
        self.scopes = [set(self.BUILTINS)]
        self.pending_reads = []
        self.errors = []

    def define(self, name):
        self.scopes[-1].add(name)

    def define_target(self, node):
        if isinstance(node, ast.Name):
            self.define(node.id)
        elif isinstance(node, (ast.Tuple, ast.List)):
            for elt in node.elts:
                self.define_target(elt)
        elif isinstance(node, ast.Starred):
            self.define_target(node.value)

    def _collect_locals(self, body):
        """Collect all names bound in a function/module body before analyzing inner reads."""
        names = set()

        def walk_block(stmts):
            for s in stmts:
                if isinstance(s, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)):
                    names.add(s.name)
                elif isinstance(s, ast.Import):
                    for a in s.names:
                        names.add(a.asname or a.name.split('.')[0])
                elif isinstance(s, ast.ImportFrom):
                    for a in s.names:
                        if a.name != '*':
                            names.add(a.asname or a.name)
                elif isinstance(s, ast.Assign):
                    for t in s.targets:
                        self._gather_target(t, names)
                elif isinstance(s, ast.AnnAssign) and isinstance(s.target, ast.Name):
                    names.add(s.target.id)
                elif isinstance(s, (ast.For, ast.AsyncFor)):
                    self._gather_target(s.target, names)
                    walk_block(s.body)
                    walk_block(s.orelse)
                elif isinstance(s, (ast.With, ast.AsyncWith)):
                    for item in s.items:
                        if item.optional_vars is not None:
                            self._gather_target(item.optional_vars, names)
                    walk_block(s.body)
                elif isinstance(s, ast.If):
                    walk_block(s.body)
                    walk_block(s.orelse)
                elif isinstance(s, ast.While):
                    walk_block(s.body)
                    walk_block(s.orelse)
                elif isinstance(s, ast.Try):
                    walk_block(s.body)
                    for h in s.handlers:
                        if h.name:
                            names.add(h.name)
                        walk_block(h.body)
                    walk_block(s.orelse)
                    walk_block(s.finalbody)
                elif isinstance(s, (ast.Global, ast.Nonlocal)):
                    names.update(s.names)

        walk_block(body)
        return names

    def _gather_target(self, node, names):
        if isinstance(node, ast.Name):
            names.add(node.id)
        elif isinstance(node, (ast.Tuple, ast.List)):
            for e in node.elts:
                self._gather_target(e, names)
        elif isinstance(node, ast.Starred):
            self._gather_target(node.value, names)

    def visit_Module(self, node):
        # First pre-register top-level defs/imports/assignments (since functions call later functions).
        self.scopes[-1].update(self._collect_locals(node.body))
        for stmt in node.body:
            self.visit(stmt)

    def visit_FunctionDef(self, node):
        for d in node.decorator_list:
            self.visit(d)
        for default in node.args.defaults + [d for d in node.args.kw_defaults if d is not None]:
            self.visit(default)
        params = set()
        for a in node.args.posonlyargs + node.args.args + node.args.kwonlyargs:
            params.add(a.arg)
        if node.args.vararg:
            params.add(node.args.vararg.arg)
        if node.args.kwarg:
            params.add(node.args.kwarg.arg)
        local_scope = params | self._collect_locals(node.body)
        self.scopes.append(local_scope)
        for stmt in node.body:
            self.visit(stmt)
        self.scopes.pop()

    visit_AsyncFunctionDef = visit_FunctionDef

    def visit_ClassDef(self, node):
        for d in node.decorator_list:
            self.visit(d)
        for b in node.bases:
            self.visit(b)
        self.scopes.append(self._collect_locals(node.body))
        for stmt in node.body:
            self.visit(stmt)
        self.scopes.pop()

    def visit_Lambda(self, node):
        params = {a.arg for a in node.args.posonlyargs + node.args.args + node.args.kwonlyargs}
        if node.args.vararg:
            params.add(node.args.vararg.arg)
        if node.args.kwarg:
            params.add(node.args.kwarg.arg)
        self.scopes.append(params)
        self.visit(node.body)
        self.scopes.pop()

    def _visit_comp(self, generators, exprs):
        self.scopes.append(set())
        for gen in generators:
            self.visit(gen.iter)
            self.define_target(gen.target)
            for cond in gen.ifs:
                self.visit(cond)
        for e in exprs:
            self.visit(e)
        self.scopes.pop()

    def visit_ListComp(self, node):
        self._visit_comp(node.generators, [node.elt])

    def visit_SetComp(self, node):
        self._visit_comp(node.generators, [node.elt])

    def visit_GeneratorExp(self, node):
        self._visit_comp(node.generators, [node.elt])

    def visit_DictComp(self, node):
        self._visit_comp(node.generators, [node.key, node.value])

    def visit_NamedExpr(self, node):
        self.visit(node.value)
        self.define(node.target.id)

    def visit_ImportFrom(self, node):
        if any(a.name == '*' for a in node.names):
            # Star import suppresses undefined checks in this scope.
            self.scopes[-1].add('*')

    def visit_Name(self, node):
        if isinstance(node.ctx, ast.Load):
            if any('*' in sc or node.id in sc for sc in self.scopes):
                return
            self.errors.append(f'{self.path}:{node.lineno}: undefined name {node.id!r}')


def check_python_scripts():
    step('3. Python scripts compile + AST undefined-name & CI-pitfall audit')
    scripts = sorted((DEVICE / 'scripts').glob('*.py'))
    errors = []
    for path in scripts:
        py_compile.compile(str(path), doraise=True)
        src = path.read_text()
        tree = ast.parse(src, filename=str(path))
        analyzer = ScopeAnalyzer(path.relative_to(DEVICE))
        analyzer.visit(tree)
        errors.extend(analyzer.errors)
        # Guard against uncaptured run(..., text=True) returning None (commit 1f6393c).
        if re.search(r"def run\([^)]*\btext\s*=\s*False\b[^)]*\):", src):
            if 'capture_output' not in src:
                errors.append(f'{path.relative_to(DEVICE)}: run(..., text=...) helper missing capture_output')
        # Guard against clang -g emitting .dSYM inside codesigned userland bundles (commit ea84505).
        if path.name == 'build-audio-hal.py' and "'-g'" in src:
            errors.append(f'{path.relative_to(DEVICE)}: forbidden -g flag in codesigned HAL bundle build')
    if errors:
        raise CheckFailure('\n'.join(errors))
    print(f'  OK: {len(scripts)} Python scripts compiled and passed AST audit')


def check_dts(unixnu):
    step('4. Device tree compilation (dts/fuxi.dts)')
    dtc = shutil.which('dtc')
    if not dtc:
        print('  WARN: dtc not installed; skipping DTB compile check')
        return
    soc_feeds = sorted((unixnu / 'out/feeds').glob('UniXNU-sm8550-common-*'))
    if not soc_feeds:
        raise CheckFailure('Missing UniXNU-sm8550-common feed for DTS include directory')
    with tempfile.TemporaryDirectory(prefix='fuxi-dtc-') as td:
        dtb = Path(td) / 'fuxi.dtb'
        run_cmd([dtc, '-I', 'dts', '-O', 'dtb', '-i', str(soc_feeds[-1] / 'dts'),
                 str(DEVICE / 'dts/fuxi.dts'), '-o', str(dtb)])
        print(f'  OK: dts/fuxi.dts compiled cleanly ({dtb.stat().st_size} bytes)')


def check_host_tests():
    step('5. Host C/C++ ASan/UBSan unit tests')
    clang = shutil.which('clang')
    clangxx = shutil.which('clang++')
    if not clang or not clangxx:
        raise CheckFailure('clang / clang++ required for host unit tests')
    with tempfile.TemporaryDirectory(prefix='fuxi-host-tests-') as td:
        out = Path(td)
        tests = [
            ([clang, '-std=c11', '-O2', '-Wall', '-Wextra', '-Werror', '-fsanitize=address,undefined',
              '-I', str(DEVICE / 'hal'), str(DEVICE / 'hal/tests/sheng_hal_math_host.c'), '-lm', '-o', str(out / 't_hal')],
             out / 't_hal'),
            ([clang, '-std=c11', '-O2', '-Wall', '-Wextra', '-Werror', '-fsanitize=address,undefined',
              '-I', str(DEVICE / 'camera'), str(DEVICE / 'package/tests/camera_fill_host.c'), '-o', str(out / 't_cam')],
             out / 't_cam'),
            ([clang, '-std=c11', '-O2', '-Wall', '-Wextra', '-Werror', '-fsanitize=address,undefined',
              '-I', str(DEVICE / 'package'), str(DEVICE / 'package/tests/anisetted_http_host.c'), '-o', str(out / 't_ani')],
             out / 't_ani'),
            ([clang, '-std=c11', '-O2', '-Wall', '-Wextra', '-Werror', '-fsanitize=address,undefined',
              '-I', str(DEVICE / 'package'), str(DEVICE / 'package/tests/fuxi_haptics_host.c'), '-o', str(out / 't_hap')],
             out / 't_hap'),
            ([clang, '-std=c11', '-O2', '-Wall', '-Wextra', '-Werror', '-fsanitize=address,undefined',
              '-I', str(DEVICE / 'package'), str(DEVICE / 'package/tests/thermal_policy_host.c'), '-o', str(out / 't_tpol')],
             out / 't_tpol'),
            ([clang, '-std=c11', '-O2', '-Wall', '-Wextra', '-Werror', '-fsanitize=address,undefined',
              '-I', str(DEVICE / 'package'), str(DEVICE / 'package/tests/thermallevel_host.c'), '-o', str(out / 't_tlvl')],
             out / 't_tlvl'),
            ([clangxx, '-std=c++17', '-O2', '-Wall', '-Wextra', '-Werror', '-fsanitize=address,undefined',
              '-I', str(DEVICE / 'package'), str(DEVICE / 'package/tests/wifi_state_machine_host.cpp'), '-o', str(out / 't_wsm')],
             out / 't_wsm'),
            ([clangxx, '-std=c++17', '-O2', '-Wall', '-Wextra', '-Werror', '-fsanitize=address,undefined',
              '-I', str(DEVICE / 'package'), str(DEVICE / 'package/tests/wifi_protocol_host.cpp'), '-o', str(out / 't_wp')],
             out / 't_wp'),
        ]
        for cc, exe in tests:
            run_cmd(cc)
            msg = run_cmd([str(exe)]).strip()
            print(f'  {msg}')


def check_symbol_hygiene():
    step('6. Cross-archive symbol & source reference hygiene')
    # Verify Sm8550Gcc.c vs build-fuxi-legacy-display-27.py do not both define strong sm8550_gcc_update32.
    legacy = (DEVICE / 'scripts/build-fuxi-legacy-display-27.py').read_text()
    qbt = (DEVICE / 'scripts/build-qca-bluetooth.py').read_text()
    if 'bool sm8550_gcc_update32(' in legacy and 'Sm8550Gcc.c' in qbt:
        raise CheckFailure('Duplicate strong sm8550_gcc_update32 in build-fuxi-legacy-display-27.py and Sm8550Gcc.c')
    if 'Sm8550Gcc.c' in qbt and '--weaken-symbol=_sm8550_apps_smmu_lock' not in qbt:
        raise CheckFailure('build-qca-bluetooth.py must weaken _sm8550_apps_smmu_lock/unlock on Sm8550Gcc.o')

    # Check every pkg / '<file>' reference in build-fuxi-*.py exists in package/.
    missing = []
    for script in sorted((DEVICE / 'scripts').glob('build-fuxi-*.py')):
        text = script.read_text()
        for m in re.finditer(r"pkg\s*/\s*'([^']+)'", text):
            if not (DEVICE / 'package' / m.group(1)).is_file():
                missing.append(f'{script.name}: missing package/{m.group(1)}')
    if missing:
        raise CheckFailure('\n'.join(missing))

    # Guard against XNU kernel printf()/IOLog() exceeding OS_LOG_BUFFER_MAX_SIZE (256 B / 240 B payload):
    # passing > ~40 scalar format specifiers hangs inside os_log_with_args() at 100% CPU before _doprnt().
    spec_re = re.compile(r'%(?!%)[#0\- +]*\d*(?:\.\d+)?(?:ll|l|h|hh|z)?[duxXcsfp]')
    call_re = re.compile(r'\b(?:printf|IOLog)\s*\(\s*"((?:[^"\\]|\\.)*)"')
    too_many = []
    for ext in ('*.c', '*.cpp', '*.h'):
        for src_path in sorted((DEVICE / 'package').glob(ext)):
            for lineno, line in enumerate(src_path.read_text(errors='ignore').splitlines(), 1):
                for m in call_re.finditer(line):
                    n = len(spec_re.findall(m.group(1)))
                    if n > 32:
                        too_many.append(f'{src_path.relative_to(DEVICE)}:{lineno}: printf/IOLog has {n} format specifiers (> 32 XNU os_log limit)')
    if too_many:
        raise CheckFailure('\n'.join(too_many))
    print('  OK: no duplicate GCC/SMMU locks, all package/ sources exist, and kernel printf/IOLog arg counts <= 32')


def check_porting_record(unixnu, base):
    step(f'7. Porting record check (base={base})')
    out = run_cmd([sys.executable, str(unixnu / 'scripts/porting-record.py'), 'check',
                   '--device', str(DEVICE), '--base', base]).strip()
    print(f'  {out}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--unixnu', type=Path, default=DEFAULT_UNIXNU)
    parser.add_argument('--base', default='HEAD~1', help='Git base ref for porting-record.py check')
    parser.add_argument('--skip-porting-record', action='store_true')
    args = parser.parse_args()

    t0 = time.monotonic()
    unixnu = args.unixnu.expanduser().resolve()
    try:
        check_configs()
        check_patches(unixnu)
        check_python_scripts()
        check_dts(unixnu)
        check_host_tests()
        check_symbol_hygiene()
        if not args.skip_porting_record:
            check_porting_record(unixnu, args.base)
    except CheckFailure as exc:
        print(f'\nFAIL: {exc}', file=sys.stderr)
        raise SystemExit(1)

    print(f'\nALL PRE-PUSH CHECKS PASSED in {time.monotonic() - t0:.2f}s')


if __name__ == '__main__':
    main()
