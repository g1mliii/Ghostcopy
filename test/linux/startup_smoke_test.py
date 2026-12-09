#!/usr/bin/env python3
"""Degraded-environment startup smoke test for the Linux release binary.

Launches the real Flutter Linux release binary under Xvfb across several
hostile/degraded environments and fails if the process crashes, exits early,
emits uncaught-error output, or initializes Sentry crash reporting.

Usage:
    python3 test/linux/startup_smoke_test.py [path/to/bundle/ghostcopy]
"""

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

DEFAULT_DURATION_SECONDS = 15.0
APPLICATION_ID = 'com.ghostcopy.ghostcopy'
FALLBACK_CONSENT_VERSION = '2026-11-12-v3'
CRASH_REPORTING_DISABLE_ENV = 'GHOSTCOPY_DISABLE_CRASH_REPORTING'

UNCAUGHT_ERROR_PATTERNS = (
    re.compile(r'Unhandled Exception:', re.IGNORECASE),
    re.compile(r'ERROR:flutter/runtime/dart_vm_initializer\.cc'),
    re.compile(r'EXCEPTION CAUGHT BY\b'),
    re.compile(r'The following .+ was thrown\b'),
    re.compile(r'Fatal error', re.IGNORECASE),
    re.compile(r'AddressSanitizer|UndefinedBehaviorSanitizer'),
    re.compile(r'Segmentation fault', re.IGNORECASE),
    re.compile(r'Stack Overflow', re.IGNORECASE),
    re.compile(r'Aborted \(core dumped\)'),
)

ALL_SCENARIOS = (
    'no-session-bus',
    'session-bus-no-keyring',
    'offline',
    'normal-ish',
)


def repo_root() -> Path:
    return Path(__file__).resolve().parents[2]


def read_consent_version() -> str:
    """Read the current distribution consent version from source."""
    source = repo_root() / 'lib/services/distribution_consent_service.dart'
    if source.is_file():
        match = re.search(
            r"static const version\s*=\s*'([^']+)'",
            source.read_text(encoding='utf-8'),
        )
        if match:
            return match.group(1)
    return FALLBACK_CONSENT_VERSION


def seed_consent_preferences(xdg_data_home: Path, version: str) -> None:
    """Write a valid adult consent receipt so startup reaches _appMain."""
    prefs_dir = xdg_data_home / APPLICATION_ID
    prefs_dir.mkdir(parents=True, exist_ok=True)
    receipt = json.dumps({
        'version': version,
        'country': 'US',
        'ageGroup': 'adult',
        'termsAccepted': True,
        'privacyAcknowledged': True,
        'diagnosticsAllowed': False,
        'acceptedAt': '2026-12-01T00:00:00.000Z',
        'verificationMethod': 'self-declared',
    })
    prefs = {'flutter.distribution_consent_receipt': receipt}
    (prefs_dir / 'shared_preferences.json').write_text(
        json.dumps(prefs),
        encoding='utf-8',
    )


def find_uncaught_errors(output: str) -> list[str]:
    """Return all lines matching uncaught-error or crash signatures."""
    hits = []
    for line in output.splitlines():
        if any(pattern.search(line) for pattern in UNCAUGHT_ERROR_PATTERNS):
            hits.append(line)
    return hits


def probe_offline_strategy() -> str:
    """Detect the strongest offline isolation strategy permitted here."""
    if shutil.which('unshare'):
        probe = subprocess.run(
            ['unshare', '-rn', '--', 'true'],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
            timeout=5,
        )
        if probe.returncode == 0:
            return 'unshare-userns'
        if shutil.which('sudo') and shutil.which('setpriv'):
            sudo_probe = subprocess.run(
                ['sudo', '-n', 'unshare', '-n', '--', 'true'],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
                timeout=5,
            )
            if sudo_probe.returncode == 0:
                return 'sudo-unshare'
    return 'proxy'


def build_base_env(temp_root: Path, consent_version: str) -> dict[str, str]:
    """Construct a clean, isolated environment with Sentry disabled."""
    home = temp_root / 'home'
    xdg_config = temp_root / 'config'
    xdg_data = temp_root / 'data'
    xdg_cache = temp_root / 'cache'
    xdg_runtime = temp_root / 'runtime'
    for directory in (home, xdg_config, xdg_data, xdg_cache, xdg_runtime):
        directory.mkdir(parents=True, exist_ok=True)
    xdg_runtime.chmod(0o700)
    seed_consent_preferences(xdg_data, consent_version)

    env = {
        'PATH': os.environ.get('PATH', '/usr/local/bin:/usr/bin:/bin'),
        'LANG': os.environ.get('LANG', 'C.UTF-8'),
        'LC_ALL': os.environ.get('LC_ALL', 'C.UTF-8'),
        'USER': os.environ.get('USER', 'smoke'),
        'LOGNAME': os.environ.get('LOGNAME', 'smoke'),
        'HOME': str(home),
        'XDG_CONFIG_HOME': str(xdg_config),
        'XDG_DATA_HOME': str(xdg_data),
        'XDG_CACHE_HOME': str(xdg_cache),
        'XDG_RUNTIME_DIR': str(xdg_runtime),
        # Disable Sentry crash reporting in release builds during smoke runs.
        CRASH_REPORTING_DISABLE_ENV: '1',
        # Force software rendering so headless Xvfb never fails on missing GPU.
        'LIBGL_ALWAYS_SOFTWARE': '1',
        # Avoid GTK accessibility bus warnings/attempts when no bus exists.
        'NO_AT_BRIDGE': '1',
    }
    if 'DISPLAY' in os.environ:
        env['DISPLAY'] = os.environ['DISPLAY']
    return env


def build_command(
    scenario: str,
    executable: Path,
    env: dict[str, str],
    use_xvfb: bool,
    offline_strategy: str,
) -> tuple[list[str], dict[str, str], str]:
    """Build the command argv, env, and description for one scenario."""
    cmd: list[str] = [str(executable)]
    notes = []

    if scenario == 'no-session-bus':
        for key in (
            'DBUS_SESSION_BUS_ADDRESS',
            'DBUS_SESSION_BUS_PID',
            'DBUS_SESSION_BUS_WINDOWID',
            'GNOME_KEYRING_CONTROL',
        ):
            env.pop(key, None)
        notes.append('no D-Bus session bus, empty XDG_RUNTIME_DIR')
    elif scenario in ('session-bus-no-keyring', 'offline', 'normal-ish'):
        if not shutil.which('dbus-run-session'):
            raise RuntimeError(
                'dbus-run-session is required for scenario '
                f'{scenario!r} (install package: dbus)'
            )
        cmd = ['dbus-run-session', '--', *cmd]
        if scenario == 'session-bus-no-keyring':
            notes.append('private dbus-run-session, no Secret Service')
        elif scenario == 'normal-ish':
            notes.append('private dbus-run-session, network reachable')
    else:
        raise ValueError(f'Unknown scenario: {scenario}')

    if use_xvfb:
        if not shutil.which('xvfb-run'):
            raise RuntimeError(
                'xvfb-run not found (install package: xvfb) or pass '
                '--use-current-display'
            )
        cmd = ['xvfb-run', '-a', '-s', '-screen 0 1280x800x24', *cmd]

    # Wrap network isolation outside xvfb-run and dbus-run-session so abstract
    # Unix sockets (X11 and D-Bus) remain in the same network namespace as the
    # app while all external network interfaces are removed.
    if scenario == 'offline':
        if offline_strategy == 'unshare-userns':
            cmd = [
                'unshare',
                '-rn',
                '--',
                'sh',
                '-c',
                'ip link set lo up 2>/dev/null || true; exec "$@"',
                '_',
                *cmd,
            ]
            notes.append('isolated network namespace via unshare -rn')
        elif offline_strategy == 'sudo-unshare':
            uid = str(os.getuid())
            gid = str(os.getgid())
            env_pairs = [f'{k}={v}' for k, v in sorted(env.items())]
            cmd = [
                'sudo',
                '-n',
                'unshare',
                '-n',
                '--',
                'sh',
                '-c',
                'ip link set lo up 2>/dev/null || true; '
                'uid="$1"; gid="$2"; shift 2; '
                'exec setpriv --reuid="$uid" --regid="$gid" '
                '--clear-groups -- env -i "$@"',
                '_',
                uid,
                gid,
                *env_pairs,
                *cmd,
            ]
            notes.append('isolated network namespace via sudo unshare -n')
        else:
            for key in (
                'http_proxy',
                'https_proxy',
                'HTTP_PROXY',
                'HTTPS_PROXY',
                'ALL_PROXY',
            ):
                env[key] = 'http://127.0.0.1:1'
            env['NO_PROXY'] = '127.0.0.1,localhost'
            notes.append('unroutable proxy fallback (unshare unavailable)')

    return cmd, env, ', '.join(notes)


def terminate_process_group(proc: subprocess.Popen[bytes]) -> None:
    """Terminate the entire process group cleanly, escalating to SIGKILL."""
    if proc.poll() is not None:
        return
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait(timeout=5)


def run_scenario(
    scenario: str,
    executable: Path,
    duration: float,
    use_xvfb: bool,
    consent_version: str,
    offline_strategy: str,
) -> tuple[bool, str]:
    """Run one degraded-environment startup scenario and return (ok, summary)."""
    with tempfile.TemporaryDirectory(
        prefix=f'ghostcopy-smoke-{scenario}-'
    ) as tmp:
        temp_root = Path(tmp)
        env = build_base_env(temp_root, consent_version)
        cmd, env, note = build_command(
            scenario, executable, env, use_xvfb, offline_strategy
        )
        log_path = temp_root / 'output.log'
        print(f'==> [{scenario}] starting ({note}) for {duration:.1f}s...', flush=True)

        started = time.monotonic()
        with log_path.open('wb') as log_file:
            proc = subprocess.Popen(
                cmd,
                cwd=str(temp_root),
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=log_file,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
            exited_early = False
            early_code = None
            try:
                early_code = proc.wait(timeout=duration)
                exited_early = True
            except subprocess.TimeoutExpired:
                terminate_process_group(proc)
        elapsed = time.monotonic() - started
        output = log_path.read_text(encoding='utf-8', errors='replace')

        errors = find_uncaught_errors(output)
        sentry_dirs = [
            temp_root / '.sentry-native',
            temp_root / 'cache/ghostcopy/sentry-native',
        ]
        created_sentry = [str(p) for p in sentry_dirs if p.exists()]

        failures = []
        if exited_early:
            failures.append(
                f'process exited early after {elapsed:.2f}s with code {early_code}'
            )
        if errors:
            failures.append(
                'uncaught-error output detected:\n    ' + '\n    '.join(errors[:10])
            )
        if created_sentry:
            failures.append(
                'Sentry crash database was created despite disable env var: '
                + ', '.join(created_sentry)
            )

        if failures:
            detail = '\n'.join(f'  - {f}' for f in failures)
            tail = '\n'.join(output.splitlines()[-40:])
            return (
                False,
                f'FAIL [{scenario}]:\n{detail}\n--- captured output (last 40 lines) ---\n{tail}\n--- end output ---',
            )
        return (
            True,
            f'PASS [{scenario}] ({elapsed:.1f}s, {len(output.splitlines())} log lines)',
        )


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        'executable',
        nargs='?',
        default=str(repo_root() / 'build/linux/x64/release/bundle/ghostcopy'),
        help='Path to the Linux release ghostcopy binary',
    )
    parser.add_argument(
        '--duration',
        type=float,
        default=DEFAULT_DURATION_SECONDS,
        help=f'Seconds each scenario must stay alive (default: {DEFAULT_DURATION_SECONDS})',
    )
    parser.add_argument(
        '--scenario',
        action='append',
        choices=ALL_SCENARIOS,
        help='Scenario(s) to run (default: all)',
    )
    parser.add_argument(
        '--use-current-display',
        action='store_true',
        help='Use the existing DISPLAY instead of wrapping in xvfb-run',
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    if sys.platform != 'linux':
        print(
            'startup_smoke_test.py only runs on Linux.',
            file=sys.stderr,
        )
        return 2

    args = parse_args(sys.argv[1:] if argv is None else argv)
    executable = Path(args.executable).resolve(strict=True)
    scenarios = args.scenario or list(ALL_SCENARIOS)
    use_xvfb = not args.use_current_display
    consent_version = read_consent_version()
    offline_strategy = probe_offline_strategy()

    all_ok = True
    for scenario in scenarios:
        ok, summary = run_scenario(
            scenario=scenario,
            executable=executable,
            duration=args.duration,
            use_xvfb=use_xvfb,
            consent_version=consent_version,
            offline_strategy=offline_strategy,
        )
        print(summary, flush=True)
        if not ok:
            all_ok = False

    return 0 if all_ok else 1


if __name__ == '__main__':
    raise SystemExit(main())
