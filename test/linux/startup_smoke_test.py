#!/usr/bin/env python3
"""Launch the real Linux release binary in hostile environments.

Unit tests cannot see the failures that have actually shipped on Linux: they
come from the machine, not the code. 1.0.13 crashed at launch when run as root
with no D-Bus session bus (`sudo ghostcopy`), because a plugin subscribed to a
D-Bus signal on a bus that was not there (tasks/lessons.md, 2026-12-02). This
starts `build/linux/x64/release/bundle/ghostcopy` under an X server in several
such environments, leaves it running for a while, and fails if it crashes,
exits early, or prints an uncaught error.

Scenarios (all run with no route to the network unless --online is given, so a
run never signs in to or writes to the production Supabase project):

  no-session-bus   No DBUS_SESSION_BUS_ADDRESS and an empty XDG_RUNTIME_DIR,
                   as root inside a user namespace - what `sudo ghostcopy`
                   looks like to the app. The 2026-12-02 crash.
  bus-no-keyring   A private session bus (dbus-run-session), but no Secret
                   Service on it, so libsecret has nowhere to keep the key.
  offline          A full session - bus and an unlocked gnome-keyring - with
                   no network at all.
  desktop-session  The same full session, launched twice: the second launch
                   must hand over to the first and exit 0, and the first must
                   then show its window and keep running. With --online this
                   one reaches the real backend.

Release builds report crashes to Sentry; every run sets
GHOSTCOPY_DISABLE_CRASH_REPORTING=1 and seeds a setup receipt that declines
diagnostics, so nothing from here reaches the production issue list.

Needs: an X display (run under `xvfb-run -a`), `unshare` with unprivileged user
namespaces, `ip` (iproute2), `dbus-run-session`, `gnome-keyring-daemon` and
`xwininfo` (x11-utils). On
Ubuntu 24.04 user namespaces are restricted by AppArmor; CI lifts that with
`sysctl kernel.apparmor_restrict_unprivileged_userns=0`.

    xvfb-run -a python3 test/linux/startup_smoke_test.py \\
        build/linux/x64/release/bundle/ghostcopy
"""

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time

REPO = Path(__file__).resolve().parents[2]


def _from_source(relative, pattern, fallback):
    """The first group of [pattern] in the repo file [relative], so a rename
    there cannot silently desynchronise this test. [fallback] is for running
    the script outside a checkout."""
    source = REPO / relative
    if source.is_file():
        match = re.search(pattern, source.read_text(encoding='utf-8'))
        if match:
            return match.group(1)
    return fallback


APPLICATION_ID = _from_source('tool/linux_integration.py', r"APP_ID = '([^']+)'",
                              'com.ghostcopy.ghostcopy')
# Must name the variable SentryCrashReportingService reads, or Sentry stays on.
CRASH_REPORTING_OPT_OUT = _from_source(
    'lib/services/impl/crash_reporting_service.dart',
    r"crashReportingOptOutVariable = '([^']+)'", 'GHOSTCOPY_DISABLE_CRASH_REPORTING')

# Read from IDistributionConsentService, so bumping the notice does not
# silently turn every run into a first-run-setup run.
def consent_version():
    return _from_source('lib/services/distribution_consent_service.dart',
                        r"static const version\s*=\s*'([^']+)'", '2026-11-12-v3')

# Output that means an error escaped every handler, or the process died.
# The Flutter engine prints uncaught Dart errors as
# "[ERROR:flutter/runtime/dart_vm_initializer.cc(40)] Unhandled Exception: ...",
# release mode included, even though the app silences debugPrint there.
FATAL_OUTPUT = [
    re.compile(r'Unhandled Exception'),
    re.compile(r'EXCEPTION CAUGHT BY'),
    re.compile(r'AddressSanitizer|UndefinedBehaviorSanitizer'),
    re.compile(r'Stack Overflow', re.IGNORECASE),
    re.compile(r'\[FATAL:'),
    re.compile(r'Segmentation fault|core dumped|Aborted \(core'),
    re.compile(r'Gtk-ERROR|GLib-ERROR'),
    re.compile(r'Error waiting for a debug connection'),
]

# Window titles, read from the X server while the app runs: the desktop
# window service titles the main window "GhostCopy" once startup has got that
# far, and first-run setup opens a "GhostCopy setup" window instead. Release
# builds print almost nothing, so this is the evidence startup completed.
MAIN_WINDOW = '"GhostCopy"'
SETUP_WINDOW = '"GhostCopy setup"'

SCENARIOS = {
    'no-session-bus': {'bus': 'none', 'second_launch': False},
    'bus-no-keyring': {'bus': 'bare', 'second_launch': False},
    'offline': {'bus': 'keyring', 'second_launch': False},
    'desktop-session': {'bus': 'keyring', 'second_launch': True},
}


def seed_preferences(data_home):
    """Write an accepted setup receipt so the app starts past first-run setup.

    [data_home] is the run's XDG_DATA_HOME. Diagnostics are declined in the
    receipt, which on its own keeps Sentry from starting.
    """
    receipt = {
        'version': consent_version(),
        'country': 'US',
        'ageGroup': 'adult',
        'termsAccepted': True,
        'privacyAcknowledged': True,
        'diagnosticsAllowed': False,
        'acceptedAt': datetime.now(timezone.utc).isoformat(),
        'verificationMethod': 'self-declared',
    }
    store = data_home / APPLICATION_ID
    store.mkdir(parents=True)
    (store / 'shared_preferences.json').write_text(json.dumps({
        'flutter.distribution_consent_receipt': json.dumps(receipt),
    }))


def make_environment(root, display, xauthority):
    """A clean environment under [root]: nothing leaks in from the caller's
    session, in particular not its DBUS_SESSION_BUS_ADDRESS."""
    home = root / 'home'
    runtime = root / 'runtime'
    for directory in (home, runtime):
        directory.mkdir(parents=True)
    runtime.chmod(0o700)
    data_home = home / '.local' / 'share'
    seed_preferences(data_home)
    env = {
        'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
        'HOME': str(home),
        'USER': 'smoke',
        'LANG': 'C.UTF-8',
        'DISPLAY': display,
        'XDG_RUNTIME_DIR': str(runtime),
        'XDG_DATA_HOME': str(data_home),
        'XDG_CONFIG_HOME': str(home / '.config'),
        'XDG_CACHE_HOME': str(home / '.cache'),
        'GDK_BACKEND': 'x11',
        CRASH_REPORTING_OPT_OUT: '1',
    }
    if xauthority:
        env['XAUTHORITY'] = xauthority
    return env


def inner_script(binary, scenario, online, duration):
    """The shell that runs inside the namespace for [scenario]."""
    app = shlex.quote(str(binary))
    lines = ['set -u']
    if not online:
        # A fresh network namespace has only a loopback device, and it is down.
        # The single-instance guard listens on loopback, so bring that up and
        # nothing else: there is no route anywhere.
        lines.append('ip link set lo up')
        # package:dbus falls back to /run/user/<uid>/bus, and the namespaced
        # uid is 0. An empty tmpfs over /run/user means no fallback bus,
        # whether or not root has a session on this machine.
        lines.append('if [ -d /run/user ]; then mount -t tmpfs tmpfs /run/user; fi')
    if scenario['second_launch']:
        launch_wait = max(4, duration // 2)
        body = '\n'.join([
            f'{app} & first=$!',
            f'sleep {launch_wait}',
            'if ! kill -0 "$first" 2>/dev/null; then',
            '  wait "$first"; status=$?',
            '  echo "SMOKE: first instance exited with $status before the second launch"',
            '  exit "$status"',
            'fi',
            f'timeout 15 {app}; status=$?',
            'echo "SMOKE: second launch exited with $status"',
            '[ "$status" -eq 0 ] || exit 90',
            'wait "$first"',
        ])
    else:
        body = f'exec {app}'
    if scenario['bus'] == 'keyring':
        # An unlocked login keyring with the Secret Service on the session bus,
        # as a desktop login provides. Created on first use under $HOME.
        body = ('printf smoke | gnome-keyring-daemon --unlock --components=secrets'
                ' >/dev/null\n' + body)
    if scenario['bus'] == 'none':
        lines.append(body)
    else:
        lines.append('exec dbus-run-session -- sh -c ' + shlex.quote(body))
    return '\n'.join(lines)


def run_scenario(name, binary, workdir, display, xauthority, duration, online):
    scenario = SCENARIOS[name]
    root = workdir / name
    env = make_environment(root, display, xauthority)
    script = inner_script(binary, scenario, online, duration)
    command = ['sh', '-c', script]
    if not online:
        # -r maps this user to root inside, -n gives an empty network
        # namespace. Running as (namespaced) root with no bus is exactly what
        # `sudo ghostcopy` presents to the app.
        command = ['unshare', '-rnm'] + command
    log_path = root / 'output.log'
    windows = ''
    started = time.monotonic()
    with log_path.open('w') as log:
        process = subprocess.Popen(command, env=env, cwd=root, stdout=log,
                                   stderr=subprocess.STDOUT,
                                   start_new_session=True)
        try:
            exit_code = process.wait(timeout=duration)
        except subprocess.TimeoutExpired:
            exit_code = None
            windows = subprocess.run(['xwininfo', '-root', '-tree'], env=env,
                                     capture_output=True, text=True).stdout
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGTERM)
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait()
    elapsed = time.monotonic() - started
    output = log_path.read_text(errors='replace')

    problems = []
    if exit_code is not None:
        how = (f'signal {-exit_code}' if exit_code < 0
               else f'exit code {exit_code}')
        problems.append(f'exited after {elapsed:.1f}s with {how}; '
                        f'it should still have been running at {duration}s')
    for pattern in FATAL_OUTPUT:
        for line in output.splitlines():
            if pattern.search(line):
                problems.append(f'output: {line.strip()}')
    if exit_code is None and SETUP_WINDOW in windows:
        problems.append('stopped at first-run setup - is the seeded receipt still valid?')
    elif exit_code is None and MAIN_WINDOW not in windows:
        problems.append('no "GhostCopy" window: startup never reached the window service')
    # Sentry creates its native crash database on init. With the opt-out set
    # and diagnostics declined it must never have started.
    sentry = [str(path) for path in root.rglob('*sentry-native*')]
    if sentry:
        problems.append('Sentry started despite the opt-out: ' + ', '.join(sentry))
    if scenario['second_launch'] and 'SMOKE: second launch exited with 0' not in output:
        problems.append('the second launch did not hand over and exit 0')
    return problems, output, log_path


def check_prerequisites(online):
    tools = ['dbus-run-session', 'gnome-keyring-daemon', 'xwininfo']
    if not online:
        tools += ['unshare', 'ip']
    missing = [tool for tool in tools if shutil.which(tool) is None]
    if missing:
        sys.exit(f'Missing tools: {", ".join(missing)}')
    if not os.environ.get('DISPLAY'):
        sys.exit('No DISPLAY. Run under xvfb-run -a.')
    if online and Path('/run/user/0/bus').exists():
        # Without the namespace there is no tmpfs over /run/user to hide it.
        print('warning: /run/user/0/bus exists; with --online, no-session-bus '
              'may find a bus', file=sys.stderr)
    if not online:
        probe = subprocess.run(['unshare', '-rnm', 'true'], capture_output=True, text=True)
        if probe.returncode != 0:
            sys.exit('Cannot create a user and network namespace '
                     f'({probe.stderr.strip()}). On Ubuntu 24.04: sudo sysctl -w '
                     'kernel.apparmor_restrict_unprivileged_userns=0')


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('binary', type=Path)
    parser.add_argument('--scenario', action='append', choices=sorted(SCENARIOS),
                        help='run only these (repeatable); default all')
    parser.add_argument('--duration', type=int, default=18,
                        help='seconds each launch must survive (default 18)')
    parser.add_argument('--online', action='store_true',
                        help='let the launches reach the network, and so the '
                             'production backend; for local use only')
    parser.add_argument('--keep', type=Path,
                        help='write each scenario\'s output under this directory')
    args = parser.parse_args()

    binary = args.binary.resolve(strict=True)
    check_prerequisites(args.online)
    names = args.scenario or list(SCENARIOS)
    workdir = Path(tempfile.mkdtemp(prefix='ghostcopy-smoke-'))
    failures = 0
    try:
        for name in names:
            problems, output, log_path = run_scenario(
                name, binary, workdir, os.environ['DISPLAY'],
                os.environ.get('XAUTHORITY'), args.duration, args.online)
            if args.keep:
                args.keep.mkdir(parents=True, exist_ok=True)
                shutil.copy(log_path, args.keep / f'{name}.log')
            if problems:
                failures += 1
                print(f'FAIL {name}')
                for problem in problems:
                    print(f'  - {problem}')
                print('  --- last output ---')
                for line in output.splitlines()[-40:]:
                    print(f'  | {line}')
            else:
                print(f'ok   {name}')
            sys.stdout.flush()
    finally:
        shutil.rmtree(workdir, ignore_errors=True)
    if failures:
        sys.exit(f'{failures} of {len(names)} startup scenarios failed')


if __name__ == '__main__':
    main()
