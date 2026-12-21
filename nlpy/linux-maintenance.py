#!/usr/bin/env python3
# Written by Luki Hackwell <dev.networkluki@gmail.com>
"""Interactive Linux package maintenance (Python 3.9+)."""

import argparse
import fcntl
import logging
import os
import shlex
import shutil
import stat
import subprocess
import sys
from contextlib import contextmanager
from pathlib import Path

PATH = '/usr/sbin:/usr/bin:/sbin:/bin'
LOCK = '/run/linux-maintenance.lock'
LOG = logging.getLogger('linux-maintenance')
APT = ['apt-get', '-o', 'APT::Get::Assume-Yes=false']
UPGRADE = ['--with-new-pkgs', '--no-remove', 'upgrade']


def distro():
    if sys.platform != 'linux':
        raise RuntimeError('Linux is required.')
    path = Path('/etc/os-release')
    if not path.exists():
        path = Path('/usr/lib/os-release')
    for line in path.read_text(encoding='utf-8').splitlines():
        if line.startswith('ID='):
            parts = shlex.split(line[3:])
            if len(parts) == 1 and parts[0] in ('debian', 'ubuntu', 'arch'):
                return parts[0]
            break
    raise RuntimeError('Unsupported distribution (Debian, Ubuntu, Arch only).')


def run(command, capture=False):
    executable = shutil.which(command[0], path=PATH)
    if executable is None:
        raise RuntimeError(f'Missing executable: {command[0]}')
    LOG.info('Running: %s', shlex.join(command))
    env = {'PATH': PATH, 'HOME': '/root', 'LC_ALL': 'C',
           'TERM': os.environ.get('TERM', 'dumb')}
    # Do not impose a kill timeout on package transactions.
    return subprocess.run([executable, *command[1:]], check=True,
                          stdout=subprocess.PIPE if capture else None,
                          text=True, env=env, cwd='/')


@contextmanager
def exclusive_lock():
    fd = os.open(LOCK, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != 0
                or info.st_nlink != 1 or info.st_mode & 0o077):
            raise RuntimeError('Unsafe lock file.')
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as exc:
            raise RuntimeError('Another maintenance instance is running.') from exc
        yield
    finally:
        os.close(fd)


def check_apt():
    result = run(['dpkg', '--audit'], capture=True)
    if result.stdout.strip():
        LOG.error('dpkg audit:\n%s', result.stdout.strip())
        raise RuntimeError('Resolve the dpkg audit findings before continuing.')
    run(APT + ['check'])


def plan_steps(system, autoremove, clean, paccache):
    if system in ('debian', 'ubuntu'):
        steps = [['dpkg', '--audit'], APT + ['check'],
                 APT + ['--error-on=any', 'update'],
                 APT + ['-s'] + UPGRADE, APT + UPGRADE]
        if autoremove:
            steps += [APT + ['-s', 'autoremove'], APT + ['autoremove']]
        steps += [['dpkg', '--audit'], APT + ['check']]
        if clean:
            steps += [APT + ['autoclean']]
        return steps
    steps = [['pacman', '-Dk'], ['pacman', '-Syu'], ['pacman', '-Dk']]
    if clean and paccache:
        steps += [['paccache', '-d', '-k', '3'], ['paccache', '-r', '-k', '3']]
    return steps


def maintain(system, autoremove, clean, paccache):
    if system in ('debian', 'ubuntu'):
        check_apt()
        run(APT + ['--error-on=any', 'update'])
        run(APT + ['-s'] + UPGRADE)
        run(APT + UPGRADE)
        if autoremove:
            run(APT + ['-s', 'autoremove'])
            if input('Type REMOVE to approve orphan removal: ') == 'REMOVE':
                run(APT + ['autoremove'])
            else:
                LOG.warning('Orphan removal skipped.')
        check_apt()
        if clean:
            run(APT + ['autoclean'])
    else:
        run(['pacman', '-Dk'])
        run(['pacman', '-Syu'])
        run(['pacman', '-Dk'])
        if clean and paccache:
            run(['paccache', '-d', '-k', '3'])
            run(['paccache', '-r', '-k', '3'])


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--apply', action='store_true', help='Run interactive maintenance')
    mode.add_argument('--dry-run', action='store_true', help='Print plan only (default)')
    parser.add_argument('--autoremove', action='store_true', help='Debian/Ubuntu only; requires approval')
    parser.add_argument('--no-clean', action='store_true', help='Keep the package cache')
    args = parser.parse_args(argv)
    logging.basicConfig(level=logging.INFO, format='%(asctime)s %(levelname)s %(message)s')
    try:
        system = distro()
        if system == 'arch' and args.autoremove:
            parser.error('--autoremove is only supported on Debian and Ubuntu')
        clean = not args.no_clean
        paccache = bool(shutil.which('paccache', path=PATH)) if system == 'arch' else False
        LOG.info('Distribution: %s', system)
        if system == 'arch' and clean and not paccache:
            LOG.warning('paccache unavailable; cache cleanup will be skipped.')
        steps = plan_steps(system, args.autoremove, clean, paccache)
        for command in steps:
            print('PLAN:', shlex.join(command), flush=True)
        if not args.apply:
            LOG.info('Plan only: no package commands executed.')
            return 0
        if os.geteuid() != 0:
            raise RuntimeError('--apply requires root (use sudo).')
        if not sys.stdin.isatty() or not sys.stdout.isatty():
            raise RuntimeError('--apply requires an interactive terminal.')
        for command in steps:
            if not shutil.which(command[0], path=PATH):
                raise RuntimeError(f'Missing executable: {command[0]}')
        if system == 'arch':
            LOG.warning('Review https://archlinux.org/news/ before proceeding.')
        LOG.warning('Package upgrades may restart services. Verify your backup/snapshot first.')
        if input('Type APPLY to confirm readiness and start: ') != 'APPLY':
            LOG.warning('Cancelled; no changes made.')
            return 0
        with exclusive_lock():
            before = shutil.disk_usage('/').free
            maintain(system, args.autoremove, clean, paccache)
            after = shutil.disk_usage('/').free
            LOG.info('Root filesystem free: %.2f -> %.2f GiB', before / 2**30, after / 2**30)
        LOG.info('Requested maintenance completed. Review services and reboot requirements.')
        return 0
    except (OSError, RuntimeError, subprocess.CalledProcessError, EOFError) as exc:
        LOG.error('Stopped: %s', exc)
        return 1
    except KeyboardInterrupt:
        LOG.error('Interrupted. Inspect package state before retrying.')
        return 130


if __name__ == '__main__':
    sys.exit(main())
