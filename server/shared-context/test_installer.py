import importlib.util
import json
import os
import subprocess
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import uuid

ROOT = Path(__file__).resolve().parent


def load(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / (name + '.py'))
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


installer = load('installer')
packager = load('package')


class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='ares-managed-unit-', dir=os.environ.get('ARES_TEST_TMPDIR'))
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name).resolve()
        self.action = str(uuid.uuid4())
        self.pins = {'source_commit': 'a' * 40, 'bundle_size': 512}

    def test_foreign_prefix_never_overwritten(self):
        root = self.home / '.local/share/ares-server'
        root.mkdir(parents=True)
        sentinel = root / 'data'
        sentinel.write_bytes(b'original')
        with self.assertRaisesRegex(installer.Refused, 'foreign_prefix'):
            installer.owned_root(self.home)
        self.assertEqual(sentinel.read_bytes(), b'original')
        self.assertFalse((root / 'owner').exists())

    def test_symlink_ancestor_refused(self):
        foreign = self.home / 'foreign'
        foreign.mkdir()
        (self.home / '.local').symlink_to(foreign, target_is_directory=True)
        with self.assertRaisesRegex(installer.Refused, 'symlink'):
            installer.owned_root(self.home)
        self.assertEqual(list(foreign.iterdir()), [])

    def test_symlink_owner_refused(self):
        root = self.home / '.local/share/ares-server'
        root.mkdir(parents=True, mode=0o700)
        other = self.home / 'other'
        other.write_text(installer.OWNER)
        (root / 'owner').symlink_to(other)
        with self.assertRaisesRegex(installer.Refused, 'symlink'):
            installer.owned_root(self.home)

    def test_unsafe_permissions_refused(self):
        root = installer.owned_root(self.home)
        root.chmod(0o755)
        with self.assertRaisesRegex(installer.Refused, 'unsafe_permissions'):
            installer.owned_root(self.home)

    def test_unknown_busy_lock_refuses_without_stage(self):
        root = installer.owned_root(self.home)
        (root / 'transaction.lock').mkdir()
        with patch.object(installer, 'stage') as stage:
            with self.assertRaisesRegex(installer.Refused, 'unknown_or_busy'):
                installer.execute(self.home, self.action, 'stage', self.pins)
            stage.assert_not_called()

    def test_partial_version_is_not_retried_or_deleted(self):
        root = installer.owned_root(self.home)
        version = root / 'versions' / installer.RELEASE
        version.mkdir(parents=True)
        (version / 'original').write_text('keep')
        result = installer.execute(self.home, self.action, 'stage', self.pins)
        self.assertEqual(result['state'], 'refused')
        self.assertEqual(result['reason'], 'existing_version_read_receipt')
        self.assertEqual((version / 'original').read_text(), 'keep')

    def test_another_managed_version_is_unknown_busy_not_a_fresh_install(self):
        root = installer.owned_root(self.home)
        previous = root / 'versions/previous-release'
        previous.mkdir(parents=True)
        (previous / 'data').write_bytes(b'previous-version-history')
        with patch.object(installer.urllib.request, 'urlopen') as download:
            result = installer.execute(self.home, self.action, 'stage', self.pins)
            download.assert_not_called()
        self.assertEqual(result['state'], 'refused')
        self.assertEqual((previous / 'data').read_bytes(), b'previous-version-history')
        self.assertFalse((root / 'versions' / installer.RELEASE).exists())
        with self.assertRaisesRegex(installer.Refused, 'unknown_or_busy'):
            installer.start(root, self.pins)

    def test_durable_receipt_reads_exact_target_without_install(self):
        with patch.object(installer, 'stage', return_value={'state': 'staged'}) as stage:
            result = installer.execute(self.home, self.action, 'stage', self.pins)
            readback = installer.execute(self.home, self.action, 'receipt', self.pins)
            self.assertEqual(readback, result)
            stage.assert_called_once()
            with self.assertRaises(FileExistsError):
                installer.execute(self.home, self.action, 'stage', self.pins)
            self.assertEqual(installer.execute(self.home, self.action, 'receipt', self.pins), result)

    def test_download_failure_is_durable_and_does_not_claim_readiness(self):
        with patch.object(installer.urllib.request, 'urlopen', side_effect=OSError('network unavailable')):
            result = installer.execute(self.home, self.action, 'stage', self.pins)
        self.assertEqual(result['state'], 'refused')
        self.assertEqual(result['reason'], 'download_failed')
        self.assertNotIn('runtime_describe', result)
        self.assertNotIn('network unavailable', json.dumps(result))

    def test_wrong_digest_refuses_before_any_subprocess(self):
        data = self.home / 'download'
        data.write_bytes(b'incorrect bundle')
        with patch.object(installer.urllib.request, 'urlopen', return_value=data.open('rb')):
            with patch.object(installer, 'run') as command:
                result = installer.execute(self.home, self.action, 'stage', self.pins | {'bundle_sha256': '0' * 64, 'bundle_size': data.stat().st_size})
                command.assert_not_called()
        self.assertEqual(result['reason'], 'digest_mismatch')

    def test_activation_never_happens_as_a_side_effect_of_stage(self):
        with patch.object(installer, 'stage', return_value={'state': 'staged'}):
            with patch.object(installer, 'start') as start:
                installer.execute(self.home, self.action, 'stage', self.pins)
                start.assert_not_called()

    def test_unknown_activation_refuses_second_process(self):
        root = installer.owned_root(self.home)
        version = root / 'versions' / installer.RELEASE
        (version / 'home').mkdir(parents=True)
        (version / 'pins.json').write_text(json.dumps(self.pins))
        (version / 'validation.json').write_text(json.dumps({'chat_bridge_describe': True}))
        (version / 'home/config.yaml').write_text(installer.INITIAL_CONFIG)
        (version / 'home/.env').write_text('')
        (version / 'activation.json').write_text('{"state":"starting"}')
        with patch.object(installer, 'probe') as probe:
            with self.assertRaisesRegex(installer.Refused, 'already_activated_or_unknown'):
                installer.start(root, self.pins)
            probe.assert_not_called()

    def test_wrong_source_ref_with_valid_bundle_digest_refuses_real_clone(self):
        repo = self.home / 'mini'
        repo.mkdir()
        env = os.environ | {'GIT_CONFIG_NOSYSTEM': '1', 'GIT_CONFIG_GLOBAL': os.devnull}
        def git(*args):
            return subprocess.check_output(['git', '-C', str(repo), '-c', 'core.hooksPath=/dev/null',
                '-c', 'commit.gpgsign=false', '-c', 'user.name=Test', '-c', 'user.email=test@invalid',
                *args], env=env, stderr=subprocess.DEVNULL)
        git('init', '--initial-branch=main')
        (repo / 'README').write_text('real test source')
        git('add', 'README')
        git('commit', '-m', 'test')
        bundle = self.home / 'mini.bundle'
        git('bundle', 'create', str(bundle), 'main')
        pins = self.pins | {'bundle_sha256': installer.hashlib.sha256(bundle.read_bytes()).hexdigest(), 'bundle_size': bundle.stat().st_size}
        def fixture(url, timeout):
            self.assertEqual(url, installer.BASE + '/server-source.bundle')
            return bundle.open('rb')
        with patch.object(installer.urllib.request, 'urlopen', fixture):
            result = installer.execute(self.home, self.action, 'stage', pins)
        self.assertEqual(result['state'], 'refused')
        self.assertEqual(result['reason'], 'source_mismatch')
        self.assertFalse((self.home / '.local/share/ares-server/versions' / installer.RELEASE / 'core').exists())

    def test_unpublished_template_cannot_install(self):
        with self.assertRaisesRegex(installer.Refused, 'unpackaged'):
            installer.execute(self.home, self.action, 'stage', None)

    def test_invalid_action_before_any_write(self):
        with self.assertRaises(ValueError):
            installer.execute(self.home, '../escape', 'stage', self.pins)
        self.assertEqual(list(self.home.iterdir()), [])

    def test_packager_rejects_malformed_revision_before_lookup_or_write(self):
        for token in ('main', 'HEAD', 'fc0d6d3', 'A' * 40, 'a' * 39, 'a' * 41):
            with patch.object(packager, 'git') as lookup:
                with self.assertRaisesRegex(ValueError, 'invalid_source_commit'):
                    packager.build(self.home, self.home / 'output', token)
                lookup.assert_not_called()
            self.assertFalse((self.home / 'output').exists())

    def test_packager_requires_explicit_reviewed_head_not_a_different_checkout(self):
        with patch.object(packager, 'git', return_value=('b' * 40 + '\n').encode()):
            with self.assertRaisesRegex(ValueError, 'source_commit_not_checked_out'):
                packager.build(self.home, self.home / 'output', 'a' * 40)
        self.assertFalse((self.home / 'output').exists())

    def test_own_oauth_policy_rejects_registered_google_defaults(self):
        (self.home / 'LICENSE').write_text("must not reuse Nous Research's Google Cloud OAuth Client")
        area = self.home / 'hermes_cli'
        area.mkdir()
        file = area / 'auth.py'
        file.write_text('CLIENT_ID = "123456789-default.apps.googleusercontent.com"')
        with self.assertRaisesRegex(ValueError, 'google_registered_client_default_refused'):
            packager.audit_oauth(self.home)
        file.write_text('API_KEY_ONLY = True')
        packager.audit_oauth(self.home)

    def test_oauth_provider_requires_separate_audit_not_upstream_defaults(self):
        (self.home / 'LICENSE').write_text("must not reuse Nous Research's Google Cloud OAuth Client")
        (self.home / 'plugins/model-providers/solstice').mkdir(parents=True)
        with self.assertRaisesRegex(ValueError, 'google_oauth_requires_separate_audited_client_policy'):
            packager.audit_oauth(self.home)


if __name__ == '__main__':
    unittest.main()
