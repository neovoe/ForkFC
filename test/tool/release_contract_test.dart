import 'dart:io';

import 'package:fl_clash/common/release_asset.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import '../../tool/package.dart' as package;
import '../../tool/src/package/context.dart';
import '../../tool/src/package/manifest.dart';
import '../../tool/src/package/release_contract.dart';
import '../../tool/src/package/steps.dart';

const _version = '0.9.5';

String _read(String relative) =>
    File(p.join(Directory.current.path, relative)).readAsStringSync();

/// Packages every row of the release matrix in build.yaml the way CI does,
/// with each file holding its own name, and merges them into [directory].
/// An explicit [matrix] supplies synthetic targets for checker unit tests.
Future<void> _writeRelease(
  String directory, {
  Iterable<Map<dynamic, dynamic>>? matrix,
}) async {
  final workflow = loadYaml(_read('.github/workflows/build.yaml')) as YamlMap;
  final rows =
      (((workflow['jobs'] as YamlMap)['build'] as YamlMap)['strategy']
              as YamlMap)['matrix']['include']
          as YamlList;
  final entries = <ManifestEntry>[];
  for (final row in matrix ?? rows.cast<YamlMap>()) {
    final os = ReleaseOs.values.byName(row['platform'] as String);
    final context = PackageContext(
      root: Directory.current.path,
      os: os,
      arch: os == ReleaseOs.android
          ? ReleaseArch.universal
          : ReleaseArch.values.byName(row['arch'] as String),
      line: ReleaseLine.dev,
      version: _version,
      channel: 'stable',
      commit: 'c' * 40,
      pubspecVersion: '$_version+1',
      description: '',
      outputDirectory: directory,
    );
    for (final target in package.defaultTargets[os]!) {
      final plan = package.planTarget(
        context,
        target,
        androidArches: const [
          ReleaseArch.arm64,
          ReleaseArch.armv7,
          ReleaseArch.amd64,
        ],
      );
      for (final artifact in plan.artifacts) {
        File(
          context.outputPath(artifact.name),
        ).writeAsStringSync(artifact.name);
        entries.add(await describeArtifact(context, artifact));
      }
    }
  }
  writeManifest(directory, entries);
}

Future<String> _writeContractFixture(String directory) async {
  final root = p.join(directory, 'consumers');
  for (final source in [
    siteScript,
    releaseNotesTemplate,
    homebrewCaskTemplate,
  ]) {
    final file = File(p.join(root, source));
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(_read(source).replaceAll('FlClash', 'ForkFC'));
  }
  await _writeRelease(
    directory,
    matrix: const [
      {'platform': 'android', 'arch': 'universal'},
      {'platform': 'windows', 'arch': 'amd64'},
      {'platform': 'windows', 'arch': 'arm64'},
      {'platform': 'macos', 'arch': 'amd64'},
      {'platform': 'macos', 'arch': 'arm64'},
      {'platform': 'linux', 'arch': 'amd64'},
      {'platform': 'linux', 'arch': 'arm64'},
    ],
  );
  return root;
}

void main() {
  test('reads every link of the release notes template', () {
    final names = releaseNotesAssetNames(_read(releaseNotesTemplate), _version);

    expect(names, hasLength(4));
    expect(names.toSet(), hasLength(4));
    expect(
      names,
      containsAll([
        'ForkFC-0.9.5-windows-amd64-setup.exe',
        'ForkFC-0.9.5-windows-amd64-portable.zip',
        'ForkFC-0.9.5-macos-arm64.dmg',
        'ForkFC-0.9.5-macos-amd64.dmg',
      ]),
    );
  });

  test('lists each installer the updater downloads', () {
    expect(
      updaterAssetNames(_version),
      unorderedEquals([
        'ForkFC-0.9.5-android-arm64.apk',
        'ForkFC-0.9.5-android-armv7.apk',
        'ForkFC-0.9.5-android-amd64.apk',
        'ForkFC-0.9.5-windows-amd64-setup.exe',
        'ForkFC-0.9.5-windows-arm64-setup.exe',
        'ForkFC-0.9.5-macos-arm64.dmg',
        'ForkFC-0.9.5-macos-amd64.dmg',
      ]),
    );
  });

  test('refuses a release note link that still holds a placeholder', () {
    expect(
      () => releaseNotesAssetNames(
        _read(releaseNotesTemplate).replaceFirst('ForkFC-', 'ForkFC-LINE-'),
        _version,
      ),
      throwsA(isA<PackageError>()),
    );
  });

  group('a release contract fixture', () {
    late Directory temp;

    setUp(() => temp = Directory.systemTemp.createTempSync('release_contract'));
    tearDown(() => temp.deleteSync(recursive: true));

    test('serves every name it is looked up by', () async {
      final root = await _writeContractFixture(temp.path);

      expect(releaseContractFailures(root, temp.path), []);
    });

    test('names each reader of a missing file', () async {
      final root = await _writeContractFixture(temp.path);
      File(
        p.join(temp.path, 'ForkFC-0.9.5-windows-amd64-setup.exe'),
      ).deleteSync();

      const missing = 'ForkFC-0.9.5-windows-amd64-setup.exe, which is missing';
      expect(releaseContractFailures(root, temp.path), [
        '$siteScript looks for $missing',
        '$releaseNotesTemplate looks for $missing',
        'in-app updater looks for $missing',
      ]);
    });

    test('catches a checksum file that misstates an installer', () async {
      final root = await _writeContractFixture(temp.path);
      final sums = File(p.join(temp.path, 'ForkFC-0.9.5-SHA256SUMS'));
      sums.writeAsStringSync(
        sums
            .readAsLinesSync()
            .map((line) {
              return line.endsWith('android-arm64.apk')
                  ? line.replaceRange(0, 64, '0' * 64)
                  : line;
            })
            .join('\n'),
      );

      const failure =
          'in-app updater finds no matching sha256 for '
          'ForkFC-0.9.5-android-arm64.apk in ForkFC-0.9.5-SHA256SUMS';
      expect(releaseContractFailures(root, temp.path), [failure]);
    });

    test('catches an installer left from an earlier run that neither list '
        'names', () async {
      final root = await _writeContractFixture(temp.path);
      const stale = 'ForkFC-0.9.5-android-arm64.apk';
      writeManifest(temp.path, [
        for (final entry in readManifest(temp.path))
          if (entry.name != stale) entry,
      ]);

      expect(File(p.join(temp.path, stale)).existsSync(), isTrue);
      expect(releaseContractFailures(root, temp.path), [
        'in-app updater finds no sha256 for $stale in the manifest',
      ]);
    });
  });
}
