"""Execute module lifecycle wrappers with a fake helper inside an owned sandbox."""
from pathlib import Path
import subprocess
import tempfile
import unittest

from test_shell_policy import SH

ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(SH, 'Git for Windows sh required')
class MixedVrDeliveryTests(unittest.TestCase):
    def run_fixture(self, script, paired=False, fail=False, mode=2, journal=False, requested=None, token=False):
        with tempfile.TemporaryDirectory(prefix='vd-mixedvr-delivery-', dir=Path(tempfile.gettempdir()) / 'opencode') as tmp:
            root = Path(tmp)
            if paired or token or journal or requested is not None:
                (root / 'state').mkdir()
            (root / 'payload').mkdir()
            (root / 'payload/mode.txt').write_text(f'{mode}\n')
            if paired: (root / 'state/enabled').touch()
            if token: (root / 'state/token').write_text('a'*64+'\n')
            if journal: (root / 'state/baseline').touch()
            if requested is not None: (root / 'state/requested').write_text(f'{requested}\n')
            for name in ('mixedvr.sh', 'coldstart.sh'):
                (root / name).write_text('echo "' + name + ' $1" >> ./calls\n' +
                                        ('exit 1\n' if fail and name == 'mixedvr.sh' else 'exit 0\n'), encoding='utf-8')
            source = (ROOT / 'zygisk' / script).read_text(encoding='utf-8')
            source = source.replace('/data/adb/vdhs_mixedvr', './state')
            source = source.replace('/data/adb/vdhs_zygisk.log', './service.log')
            (root / script).write_text(source, encoding='utf-8')
            runner = ('getprop() { printf 1; }\nsetprop() { :; }\nsleep() { exit 0; }\n. ./service.sh\nwait\n'
                      if script == 'service.sh' else f'sh ./{script}\nstatus=$?\nwait\nexit "$status"\n')
            (root / 'run.sh').write_text(runner, encoding='utf-8')
            result = subprocess.run([SH, './run.sh'], cwd=root, capture_output=True, text=True, timeout=15)
            calls = (root / 'calls').read_text().splitlines() if (root / 'calls').exists() else []
            return result.returncode, calls

    def test_base_new_install_does_not_start_tracking_owner(self):
        self.assertEqual(self.run_fixture('service.sh'), (0, []))

    def test_explicit_disable_survives_boot_even_with_old_enabled_marker(self):
        self.assertEqual(self.run_fixture('service.sh', paired=True, requested=0), (0, ['mixedvr.sh disable']))

    def test_base_upgrade_disables_the_old_enabled_owner(self):
        self.assertEqual(self.run_fixture('service.sh', requested=1, token=True), (0, ['mixedvr.sh disable']))

    def test_legacy_disabled_pairing_without_requested_stays_disabled(self):
        self.assertEqual(self.run_fixture('service.sh', token=True), (0, ['mixedvr.sh disable']))

    def test_paired_boot_only_restores_and_disables_the_old_owner(self):
        self.assertEqual(self.run_fixture('service.sh', paired=True), (0, ['mixedvr.sh disable']))

    def test_injection_only_never_starts_paired_companion(self):
        self.assertEqual(self.run_fixture('service.sh', paired=True, mode=1), (0, []))

    def test_injection_only_restores_existing_owned_journal(self):
        self.assertEqual(self.run_fixture('service.sh', paired=True, mode=1, journal=True), (0, ['mixedvr.sh stop']))

    def test_unpaired_uninstall_only_restores_capability(self):
        self.assertEqual(self.run_fixture('uninstall.sh'), (0, ['coldstart.sh disable']))

    def test_paired_uninstall_restores_both_helpers(self):
        self.assertEqual(self.run_fixture('uninstall.sh', paired=True), (0, ['mixedvr.sh disable', 'coldstart.sh disable']))

    def test_failed_mixedvr_restore_still_disarms_capability_and_reports_failure(self):
        self.assertEqual(self.run_fixture('uninstall.sh', paired=True, fail=True), (1, ['mixedvr.sh disable', 'coldstart.sh disable']))

    def test_legacy_disable_restores_without_replacing_token(self):
        with tempfile.TemporaryDirectory(dir=Path(tempfile.gettempdir()) / 'opencode') as tmp:
            root = Path(tmp)
            (root / 'state').mkdir()
            (root / 'state/token').write_bytes(b'existing token\n')
            (root / 'state/enabled').touch()
            (root / 'bin').mkdir()
            helper = root / 'bin/vdhs-mixedvrd'
            helper.write_text('#!/bin/sh\necho "$1" >> ./calls\n', newline='\n')
            helper.chmod(0o755)
            source = (ROOT / 'zygisk/mixedvr.sh').read_text().replace('/data/adb/vdhs_mixedvr', './state')
            (root / 'mixedvr.sh').write_text("id() { printf 0; }\nflock() { :; }\n" + source, newline='\n')
            for action in ('enable', 'start', 'disable'):
                result = subprocess.run([SH, './mixedvr.sh', action], cwd=root, capture_output=True)
                self.assertEqual(result.returncode, 0 if action == 'disable' else 1, result.stderr)
            self.assertEqual((root / 'calls').read_text().splitlines(), ['--restore'])
            self.assertFalse((root / 'state/enabled').exists())
            self.assertEqual((root / 'state/requested').read_text(), '0\n')
            self.assertEqual((root / 'state/token').read_bytes(), b'existing token\n')

    def test_management_lock_failure_leaves_choice_and_journal_untouched(self):
        for action in ('stop', 'disable', 'restore'):
            with self.subTest(action=action), tempfile.TemporaryDirectory(
                    prefix='vd-recovery-lock-', dir=Path(tempfile.gettempdir()) / 'opencode') as tmp:
                root = Path(tmp)
                (root / 'state').mkdir()
                (root / 'state/requested').write_bytes(b'1\n')
                (root / 'state/enabled').touch()
                (root / 'state/baseline').write_bytes(b'owned journal\n')
                (root / 'bin').mkdir()
                helper = root / 'bin/vdhs-mixedvrd'
                helper.write_text('#!/bin/sh\necho restore >> ./calls\n', encoding='utf-8', newline='\n')
                helper.chmod(0o755)
                source = (ROOT / 'zygisk/mixedvr.sh').read_text(encoding='utf-8')
                source = source.replace('/data/adb/vdhs_mixedvr', './state')
                (root / 'mixedvr.sh').write_text('''PATH=/usr/bin:/bin
id() { printf 0; }
flock() { printf 'lock %s\n' "$*" >> ./calls; return 1; }
''' + source, encoding='utf-8', newline='\n')
                result = subprocess.run([SH, './mixedvr.sh', action], cwd=root,
                                        capture_output=True, text=True, timeout=15)
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertEqual((root / 'calls').read_text().splitlines(), ['lock 3'])
                self.assertEqual((root / 'state/requested').read_bytes(), b'1\n')
                self.assertTrue((root / 'state/enabled').is_file())
                self.assertEqual((root / 'state/baseline').read_bytes(), b'owned journal\n')


if __name__ == '__main__': unittest.main(verbosity=2)
