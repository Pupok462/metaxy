#!/usr/bin/env python3
"""Pure/mock portability controls; subprocess.run is always stubbed here."""
import copy
import hashlib
import json
from pathlib import Path
import shutil
import stat
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import n07_coordinator as n
import prepare_n07_assets as p


TEST_IDENTITY = {'name': 'n07test', 'uid': 511, 'gid': 20, 'home': '/Users/n07test',
                 'contextClaim': 'UNPROVEN_UNTIL_SAME_SPAWN_AWAKE_SMOKE'}

def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def encoded(path, value):
    path.write_text(json.dumps(value, indent=2, sort_keys=True) + '\n')


class Portability(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir=str(Path(tempfile.gettempdir()).resolve()))
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.source = self.root / 'source'
        self.here = self.source / 'tools/lifecycle'
        self.here.mkdir(parents=True)
        for name in p.SOURCE_FILES:
            shutil.copyfile(p.HERE / name, self.here / name)
        (self.source / 'include').mkdir()
        for name in p.HEADERS:
            (self.source / 'include' / name).write_text('/* frozen test header */\n')
        self.metadata = self.root / 'metadata'
        image = self.metadata / 'BetweenNative.driver/Contents/MacOS/BetweenNative'
        image.parent.mkdir(parents=True)
        image.write_bytes(b'test image; never executed')
        for name in ('NativeInventory', 'NativeProbe'):
            (self.metadata / name).write_bytes(b'test metadata; never executed')
        self.compiler = self.root / 'clang++'
        self.compiler.write_bytes(b'test compiler; never executed')
        sdk = self.root / 'sdk'; sdk.mkdir(); (sdk / 'SDKSettings.json').write_text('{}')
        self.manifest, self.report, self.policy = [self.root / name for name in ('SourceManifest.json', 'BuildReport.json', 'Policy.json')]
        rows = [{'path': path.relative_to(self.source).as_posix(), 'sha256': digest(path), 'size': path.stat().st_size}
                for path in sorted(self.source.rglob('*')) if path.is_file()]
        encoded(self.manifest, {'files': rows})
        encoded(self.report, {'sourceManifestSha256': digest(self.manifest), 'binarySha256': digest(image),
                'architecture': 'arm64', 'sdk': str(sdk),
                'command': [str(self.compiler), '-mmacosx-version-min=15.0']})
        encoded(self.policy, {'schemaVersion': 1, 'executionIdentity': TEST_IDENTITY,
                'stagingBase': '/Library/Application Support/MetaxyNativeQA/explicit-test',
                'assetRoot': '/Library/Application Support/MetaxyNativeQA/explicit-test/n07-assets'})
        self.args = SimpleNamespace(source_tree=self.source, source_manifest=self.manifest,
                build_report=self.report, execution_policy=self.policy, metadata_tools=self.metadata,
                build_dir=self.root / 'build', output=self.root / 'output')

    def inputs(self):
        return p.validate_inputs(self.args, here=self.here)

    def test_exact_explicit_inputs_bind(self):
        result = self.inputs()
        self.assertEqual(result['inputHashes'][str(self.manifest)], digest(self.manifest))
        self.assertEqual(result['policy']['executionIdentity'], TEST_IDENTITY)
        p.verify_frozen(result)

    def test_outputs_inside_source_or_existing_refused(self):
        for target in (self.source / 'build', self.here / 'generated', self.root):
            with self.subTest(target=target):
                self.args.build_dir = target
                with self.assertRaises(RuntimeError): self.inputs()

    def test_unmanifested_duplicate_symlink_and_source_drift_refused(self):
        extra = self.source / 'extra'; extra.write_text('x')
        with self.assertRaises(RuntimeError): self.inputs()
        extra.unlink()
        rows = json.loads(self.manifest.read_text()); rows['files'].append(rows['files'][0])
        encoded(self.manifest, rows)
        with self.assertRaisesRegex(RuntimeError, 'duplicate'): self.inputs()

    def test_symlink_excluded_cache_refused(self):
        (self.source / '__pycache__').symlink_to(self.metadata, target_is_directory=True)
        with self.assertRaisesRegex(RuntimeError, 'symlink'): self.inputs()

    def test_copy_boundary_refuses_changed_bytes(self):
        path = self.metadata / 'NativeProbe'; expected = digest(path); path.write_bytes(b'changed')
        with self.assertRaisesRegex(RuntimeError, 'copy boundary'):
            p.copy_frozen(path, self.root / 'must-not-exist', expected)
        self.assertFalse((self.root / 'must-not-exist').exists())

    def test_frozen_input_drift_refused(self):
        for component in ('policy', 'report', 'metadata', 'sourceAddition'):
            with self.subTest(component=component):
                inputs = self.inputs()
                target = {'policy': self.policy, 'report': self.report,
                          'metadata': self.metadata / 'NativeProbe',
                          'sourceAddition': self.source / 'new-file'}[component]
                before = target.read_bytes() if target.exists() else None
                target.write_bytes((before or b'') + b'changed')
                with self.assertRaises(RuntimeError): p.verify_frozen(inputs)
                if before is None: target.unlink()
                else: target.write_bytes(before)

    def test_stage_layout_is_exact_not_a_default(self):
        good = json.loads(self.policy.read_text())
        self.assertEqual(n.staging_paths(good)[0].name, 'explicit-test')
        for key, value in (('stagingBase', '/tmp/stage'), ('assetRoot', '/tmp/assets'),
                           ('stagingBase', '/Library/Application Support/MetaxyNativeQA/x/../explicit-test')):
            bad = dict(good, **{key: value})
            with self.assertRaises(RuntimeError): n.staging_paths(bad)
        bad = copy.deepcopy(good); bad['executionIdentity']['uid'] = 0
        encoded(self.policy, bad)
        with self.assertRaisesRegex(RuntimeError, 'execution policy'): self.inputs()

    def mock_run(self, argv, **kwargs):
        argv = list(map(str, argv))
        if '-o' in argv:
            Path(argv[argv.index('-o') + 1]).write_bytes(b'mock compiled output; never executed')
        return SimpleNamespace(returncode=0, stdout='MOCK no subprocess executed\n', stderr='')

    def test_mock_build_never_writes_source_and_config_binds_actual(self):
        before = p.source_inventory(self.source)
        with patch.object(p, 'HERE', self.here), patch.object(p.subprocess, 'run', side_effect=self.mock_run):
            out = p.build_assets(self.args)
        self.assertEqual(p.source_inventory(self.source), before)
        config = json.loads((out / 'n07/N07-FrozenInputs.json').read_text())
        self.assertEqual(config['sourceManifestSHA256'], digest(self.manifest))
        self.assertEqual(config['installedBinarySHA256'], json.loads(self.report.read_text())['binarySha256'])
        self.assertEqual(config['executionIdentity'], TEST_IDENTITY)
        for relative, expected in config['assetSHA256'].items():
            self.assertEqual(digest(out / relative), expected)
        proof = json.loads((out / 'n07/N07-BUILD-PROOF.json').read_text())
        self.assertEqual(proof['nativeN07'], 'NOT_RUN')
        self.assertTrue((self.args.build_dir / 'BuildCommands.json').exists())

    def test_mock_compile_source_addition_refused_before_config(self):
        def mutate(argv, **kwargs):
            result = self.mock_run(argv, **kwargs)
            if '-o' in list(map(str, argv)):
                (self.source / 'injected').write_text('must refuse')
            return result
        with patch.object(p, 'HERE', self.here), patch.object(p.subprocess, 'run', side_effect=mutate):
            with self.assertRaisesRegex(RuntimeError, 'source inventory'):
                p.build_assets(self.args)
        self.assertFalse((self.args.output / 'n07/N07-FrozenInputs.json').exists())
        self.assertTrue((self.args.build_dir / 'BuildCommands.json').exists())



class AccountPolicyTests(unittest.TestCase):
    def setUp(self):
        self.config = {'executionIdentity': copy.deepcopy(TEST_IDENTITY)}
        self.record = SimpleNamespace(pw_name='n07test', pw_uid=511, pw_gid=20,
                                      pw_dir='/Users/n07test', pw_shell='/bin/zsh')
        self.fields = ('RecordName: n07test\nUniqueID: 511\nPrimaryGroupID: 20\n'
                       'NFSHomeDirectory: /Users/n07test\nUserShell: /bin/zsh')
        self.home = SimpleNamespace(st_mode=stat.S_IFDIR | 0o700, st_uid=511)
        self.search = 'n07test\t\tUniqueID = (\n    511\n)'
        self.membership = 'user is not a member of the group'

    def prove(self, fields=None, search=None, membership=None, record=None, reverse=None, home=None):
        replies = [self.fields if fields is None else fields,
                   self.search if search is None else search,
                   self.membership if membership is None else membership]
        with patch.object(n.pwd, 'getpwnam', return_value=record or self.record), \
             patch.object(n.pwd, 'getpwuid', return_value=reverse or self.record), \
             patch.object(n.Path, 'lstat', return_value=home or self.home), \
             patch.object(n, 'account_command', side_effect=replies):
            return n.check_identity(self.config)

    def test_standard_account_exact_both_search_forms(self):
        for search in (self.search, 'n07test 511'):
            with self.subTest(search=search):
                proof = self.prove(search=search)
                self.assertEqual(proof['uid'], 511)
                self.assertTrue(proof['nonAdminClaim'])
                self.assertFalse(proof['guiLoginClaim'])
                self.assertFalse(proof['microphoneAccessClaim'])

    def test_policy_invalid_or_implicit_refused(self):
        changes = [('name', 'root'), ('name', '../escape'), ('uid', 0), ('uid', True),
                   ('uid', 499), ('gid', 0), ('gid', False), ('home', '/Users/ownerfixture'),
                   ('home', TEST_IDENTITY['home'] + '/../' + TEST_IDENTITY['name']),
                   ('contextClaim', 'TCC_GRANTED')]
        for key, value in changes:
            with self.subTest(key=key, value=value):
                bad = dict(TEST_IDENTITY, **{key: value})
                with self.assertRaises(RuntimeError): n.execution_identity(bad)
        for bad in (None, {}, dict(TEST_IDENTITY, fallbackUID=501)):
            with self.assertRaises(RuntimeError): n.execution_identity(bad)

    def test_lookup_fields_and_reverse_alias_refused(self):
        for key, value in [('pw_name', 'alias'), ('pw_uid', 512), ('pw_gid', 80),
                           ('pw_dir', '/Users/other'), ('pw_shell', '/usr/bin/false')]:
            record = SimpleNamespace(**dict(vars(self.record), **{key: value}))
            with self.subTest(key=key):
                with self.assertRaises(RuntimeError): self.prove(record=record)
                with self.assertRaises(RuntimeError): self.prove(reverse=record)

    def test_dscl_wrong_missing_duplicate_alias_and_malformed_refused(self):
        for old, new in [('RecordName: n07test', 'RecordName: alias'), ('UniqueID: 511', 'UniqueID: 512'),
                         ('PrimaryGroupID: 20', 'PrimaryGroupID: 80'),
                         ('NFSHomeDirectory: /Users/n07test', 'NFSHomeDirectory: /Users/other'),
                         ('UserShell: /bin/zsh', 'UserShell: /bin/false')]:
            with self.subTest(old=old):
                with self.assertRaises(RuntimeError): self.prove(fields=self.fields.replace(old, new))
                with self.assertRaises(RuntimeError): self.prove(fields=self.fields.replace(old + '\n', '').replace(old, ''))
        for extra in ('\nRecordName: n07test', '\nUnexpected: field', '\nmalformed'):
            with self.assertRaises(RuntimeError): self.prove(fields=self.fields + extra)
        with self.assertRaises(RuntimeError): self.prove(fields=self.fields.replace('RecordName: n07test', 'RecordName: n07test alias'))

    def test_unique_search_alias_collision_empty_and_wrong_uid_refused(self):
        for value in ('', 'n07test 511\nalias 511', 'alias 511', 'n07test 512',
                      'n07test\tUniqueID = (511, 512)', 'n07test UniqueID = (511) trailing'):
            with self.subTest(value=value):
                with self.assertRaises(RuntimeError): self.prove(search=value)

    def test_admin_unknown_membership_and_unsafe_home_refused(self):
        for value in ('user is a member of the group', '', 'unknown', self.membership + '\nextra'):
            with self.assertRaises(RuntimeError): self.prove(membership=value)
        for mode, uid in ((stat.S_IFLNK | 0o700, 511), (stat.S_IFREG | 0o600, 511),
                          (stat.S_IFDIR | 0o722, 511), (stat.S_IFDIR | 0o700, 501)):
            with self.assertRaises(RuntimeError): self.prove(home=SimpleNamespace(st_mode=mode, st_uid=uid))

    def test_account_query_error_and_bounds_refused(self):
        for result in ({'returncode': 1, 'stdout': ''}, {'returncode': 0, 'stdout': 'x' * 16385}):
            with patch.object(n.life, 'command', return_value=result):
                with self.assertRaises(RuntimeError): n.account_command(['MOCK'])
        with patch.object(n.life, 'command', return_value={'returncode': 0, 'stdout': 'ok\n'}) as command:
            self.assertEqual(n.account_command(['MOCK']), 'ok')
            command.assert_called_once_with(['MOCK'], timeout=15)

    def test_changed_second_lookup_refused(self):
        bad = SimpleNamespace(**dict(vars(self.record), pw_uid=512))
        with patch.object(n.pwd, 'getpwnam', side_effect=[self.record, bad]), \
             patch.object(n.pwd, 'getpwuid', return_value=self.record), \
             patch.object(n.Path, 'lstat', return_value=self.home), \
             patch.object(n, 'account_command', side_effect=[self.fields, self.search, self.membership]):
            with self.assertRaises(RuntimeError): n.check_identity(self.config)

    def test_child_drops_and_verifies_exact_identity_before_exec(self):
        fake = SimpleNamespace(setgroups=lambda v: calls.append(('groups', v)),
            setgid=lambda v: calls.append(('gid', v)), setuid=lambda v: calls.append(('uid', v)),
            umask=lambda v: calls.append(('umask', v)), getuid=lambda: 511, geteuid=lambda: 511,
            getgid=lambda: 20, getegid=lambda: 20, getgroups=lambda: [20])
        calls = []
        with patch.object(n, 'os', fake): n.drop_identity(TEST_IDENTITY)
        self.assertEqual(calls, [('groups', [20]), ('gid', 20), ('uid', 511), ('umask', 0o077)])
        for attr, result in [('getuid', 0), ('geteuid', 0), ('getgid', 80), ('getegid', 80), ('getgroups', [20, 80])]:
            with self.subTest(attr=attr), patch.object(fake, attr, return_value=result), patch.object(n, 'os', fake):
                with self.assertRaises(RuntimeError): n.drop_identity(TEST_IDENTITY)

    def test_ready_selected_identity_exact_no_owner_fallback(self):
        child = SimpleNamespace(pid=123, poll=lambda: None)
        good = {'status': 'READY', 'pid': 123, 'realUID': 511, 'effectiveUID': 511,
                'readers': 2, 'writers': 1, 'seed': 7}
        with patch.object(n.Path, 'exists', return_value=True), \
             patch.object(n, 'read_inventory', return_value=({}, [])), \
             patch.object(n, 'defaults_equal', return_value=True):
            with patch.object(n, 'bounded_json', return_value=good):
                self.assertEqual(n.wait_ready(self.config, child, Path('/MOCK'), Path('/MOCK'), {}), good)
            for key, value in [('realUID', 501), ('effectiveUID', 0), ('pid', 124)]:
                with patch.object(n, 'bounded_json', return_value=dict(good, **{key: value})):
                    with self.assertRaises(RuntimeError): n.wait_ready(self.config, child, Path('/MOCK'), Path('/MOCK'), {})

    def test_every_spawn_identity_refusal_precedes_fs_or_process(self):
        with patch.object(n, 'check_identity', side_effect=RuntimeError('changed account')), \
             patch.object(n.subprocess, 'Popen') as popen, patch.object(n.Path, 'mkdir') as mkdir:
            with self.assertRaisesRegex(RuntimeError, 'changed account'):
                n.start_duplex(self.config, Path('/NOT-ACCESSED'), True)
            mkdir.assert_not_called(); popen.assert_not_called()


if __name__ == '__main__':
    unittest.main(verbosity=2)
