"""Verify device builds cannot package an archive or simulator by mistake."""
import json
from pathlib import Path
import sys
import tempfile
import unittest


sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'Scripts'))
from ios_build_mode import ARCHIVE_NAME, LINK_MAP_NAMES, MODES, compile_records, intermediates, release_marketing_version


class IOSBuildModeTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def test_modes_select_separate_device_products_and_cache_keys(self):
        archive, device = MODES['archive'], MODES['device']
        self.assertNotEqual(archive.cache_prefix, device.cache_prefix)
        self.assertNotEqual(archive.delivery, device.delivery)
        archived = self.root / archive.output / ARCHIVE_NAME / 'Products/Applications/Example.app'
        device_app = self.root / device.derived_data / 'Build/Products/Release-iphoneos/Example.app'
        simulator = device_app.parents[1] / 'Release-iphonesimulator/Simulator.app'
        for path in archived, simulator:
            path.mkdir(parents=True)
        self.assertEqual(archive.product(self.root, self.root / archive.output), archived)
        with self.assertRaisesRegex(ValueError, 'Expected one device app'):
            device.product(self.root, self.root / device.output)
        device_app.mkdir(parents=True)
        self.assertEqual(device.product(self.root, self.root / device.output), device_app)
        (device_app.parent / 'Other.app').mkdir()
        with self.assertRaisesRegex(ValueError, 'Expected one device app'):
            device.product(self.root, self.root / device.output)

    def test_success_requires_matching_action_log_and_zero_status(self):
        for mode in MODES.values():
            with self.subTest(action=mode.action):
                result = self.root / f'{mode.action}-result.json'
                log = self.root / f'{mode.action}.log'
                result.write_text('{"exit_code": 0}')
                other = 'BUILD' if mode.action == 'archive' else 'ARCHIVE'
                log.write_text(f'** {other} SUCCEEDED **\n')
                with self.assertRaisesRegex(ValueError, 'Missing Xcode success'):
                    mode.successful_result(self.root)
                log.write_text(f'** {mode.action.upper()} SUCCEEDED **\n')
                self.assertEqual(mode.successful_result(self.root), {'exit_code': 0})
                result.write_text(json.dumps({'exit_code': 65}))
                with self.assertRaisesRegex(ValueError, 'exit code 65'):
                    mode.successful_result(self.root)

    def test_linker_and_packager_use_the_same_maps_for_both_actions(self):
        project = json.loads((Path(__file__).resolve().parents[2] / 'project.yml').read_text(encoding='utf-8'))
        archive, device = MODES['archive'], MODES['device']
        self.assertEqual(archive.product_options(self.root), ['-archivePath', str(self.root / archive.output / ARCHIVE_NAME)])
        self.assertEqual(project['settings']['base']['YINGXIA_LINK_MAP_DIR'], f'$(SRCROOT)/{archive.output}')
        option, = device.product_options(self.root)
        key, value = option.split('=', 1)
        self.assertEqual(key, 'YINGXIA_LINK_MAP_DIR')
        self.assertEqual(Path(value), self.root / device.derived_data / 'LinkMaps')
        for target, name in zip(('TVBox-iOS', 'YingxiaAether'), LINK_MAP_NAMES, strict=True):
            settings = project['targets'][target]['settings']['base']
            self.assertEqual(settings['LD_GENERATE_MAP_FILE'], 'YES')
            self.assertEqual(settings['LD_MAP_FILE_PATH'], f'$({key})/{name}')

    def test_version_follows_the_release_app_setting_when_versions_change(self):
        app = {
            'base': {'MARKETING_VERSION': '2.1'},
            'configs': {'Release': {'MARKETING_VERSION': '2.2'}},
        }
        project = {
            'settings': {
                'base': {'MARKETING_VERSION': '1.0'},
                'configs': {'Release': {'MARKETING_VERSION': '1.1'}},
            },
            'targets': {'TVBox-iOS': {'settings': app}},
        }
        self.assertEqual(release_marketing_version(project), '2.2')
        del app['configs']
        self.assertEqual(release_marketing_version(project), '2.1')
        del app['base']
        self.assertEqual(release_marketing_version(project), '1.1')
        del project['settings']['configs']
        self.assertEqual(release_marketing_version(project), '1.0')
        del project['settings']['base']
        with self.assertRaisesRegex(ValueError, 'MARKETING_VERSION'):
            release_marketing_version(project)

    def test_metrics_count_only_build_intermediates_and_swift_compile_records(self):
        self.assertEqual(intermediates(self.root), {'object_files': 0, 'build_databases': 0})
        for relative in ('Build/Intermediates.noindex/Foo.build/Objects-normal/arm64/Foo.o',
                         'Build/Intermediates.noindex/XCBuildData/build.db', 'Build/Products/unused.o'):
            path = self.root / relative
            path.parent.mkdir(parents=True)
            path.touch()
        self.assertEqual(intermediates(self.root), {'object_files': 1, 'build_databases': 1})
        log = self.root / 'build.log'
        log.write_text("SwiftCompile normal arm64 x (in target 'TVBox-iOS' from project 'Yingxia-iOS')\n"
                       "SwiftCompile normal arm64 y (in target 'TVCore' from project 'TVCore')\n"
                       "SwiftDriver TVBox-iOS normal arm64\n"
                       "SwiftCompile (1 task) | 3.264 seconds\n"
                       "SwiftCompile (2 tasks) | 5.107 seconds\n")
        self.assertEqual(compile_records(log), {'swift_compile_records': 2, 'app_swift_compile_records': 1})
