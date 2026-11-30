"""Xcode products and build measurements for device IPAs."""
from dataclasses import dataclass
import json
import os
from pathlib import Path


ARCHIVE_NAME = 'Yingxia-local-iOS16.1.xcarchive'
LINK_MAP_NAMES = ('ios-linkmap.txt', 'ios-aether-linkmap.txt')


@dataclass(frozen=True)
class BuildMode:
    action: str
    derived_data: str
    output: str
    delivery: str
    cache_prefix: str

    def product_options(self, root):
        if self.action == 'archive':
            return ['-archivePath', str(root / self.output / ARCHIVE_NAME)]
        return [f'YINGXIA_LINK_MAP_DIR={root / self.derived_data / "LinkMaps"}']

    def successful_result(self, output):
        result = json.loads((output / f'{self.action}-result.json').read_text())
        if result['exit_code'] != 0:
            raise ValueError(f'Xcode {self.action} failed with exit code {result["exit_code"]}')
        marker = f'** {self.action.upper()} SUCCEEDED **'
        with (output / f'{self.action}.log').open(errors='replace') as lines:
            if not any(line.strip() == marker for line in lines):
                raise ValueError(f'Missing Xcode success marker: {marker}')
        return result

    def product(self, root, output):
        if self.action == 'archive':
            products = output / ARCHIVE_NAME / 'Products/Applications'
        else:
            products = root / self.derived_data / 'Build/Products/Release-iphoneos'
        apps = sorted(path for path in products.glob('*.app') if path.is_dir())
        if len(apps) != 1:
            raise ValueError(f'Expected one device app in {products}, found {apps}')
        return apps[0]


MODES = {
    'archive': BuildMode('archive', 'build/DerivedData-iOS16', 'build/ipa',
                         'artifacts/latest', 'ios-build-v1'),
    'device': BuildMode('build', 'build/DerivedData-iOS16-device', 'build/ipa-device',
                        'artifacts/latest-device', 'ios-device-v1'),
}


def release_marketing_version(project):
    for settings in (project['targets']['TVBox-iOS']['settings'], project['settings']):
        release = settings.get('configs', {}).get('Release', {})
        for values in (release, settings.get('base', {})):
            if 'MARKETING_VERSION' in values:
                return str(values['MARKETING_VERSION'])
    raise ValueError('Missing MARKETING_VERSION for TVBox-iOS Release in project.yml')


def intermediates(derived_data):
    objects = databases = 0
    for directory, _, files in os.walk(derived_data / 'Build/Intermediates.noindex'):
        objects += sum(name.endswith('.o') for name in files)
        if Path(directory).name == 'XCBuildData' and 'build.db' in files:
            databases += 1
    return {'object_files': objects, 'build_databases': databases}


def compile_records(log_path):
    total = app = 0
    with log_path.open(encoding='utf-8', errors='replace') as lines:
        for line in lines:
            if line.startswith('SwiftCompile ') and not line.startswith('SwiftCompile ('):
                total += 1
                if "(in target 'TVBox-iOS' from project " in line:
                    app += 1
    return {'swift_compile_records': total, 'app_swift_compile_records': app}
