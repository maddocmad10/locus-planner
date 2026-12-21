import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/security/database_security_options.dart';
import 'package:path/path.dart' as p;

void main() {
  test('a smoke marker must be inside an isolated temp profile', () async {
    final profile = await Directory.systemTemp.createTemp('locus-smoke-test-');
    addTearDown(() => profile.delete(recursive: true));
    final valid = p.join(profile.path, 'planner.ready');
    expect(
      DatabaseSecurity.smokeReadyFile(valid)?.path,
      p.join(await profile.resolveSymbolicLinks(), 'planner.ready'),
    );
    expect(
      DatabaseSecurity.smokeReadyFile(p.join(profile.path, 'planner.txt')),
      isNull,
    );
    final outside = p.join(
      Directory.systemTemp.absolute.parent.path,
      'planner.ready',
    );
    expect(DatabaseSecurity.smokeReadyFile(outside), isNull);
  });

  test(
    'a smoke marker cannot point at another temp file through a link',
    () async {
      if (Platform.isWindows) return;
      final profile = await Directory.systemTemp.createTemp(
        'locus-smoke-link-',
      );
      addTearDown(() => profile.delete(recursive: true));
      final marker = await Link(
        p.join(profile.path, 'planner.ready'),
      ).create(p.join(profile.path, 'other.txt'));
      expect(DatabaseSecurity.smokeReadyFile(marker.path), isNull);
    },
  );

  test(
    'a Windows temp junction cannot redirect the profile outside temp',
    () async {
      final profile = await Directory.systemTemp.createTemp(
        'locus-junction-test-',
      );
      addTearDown(() => profile.delete(recursive: true));
      final build = await Directory('build').create(recursive: true);
      final outside = await build.createTemp('locus-profile-fixture-');
      addTearDown(() => outside.delete(recursive: true));
      final linkPath = p.join(profile.path, 'redirect');
      final created = await Process.run(
        'pwsh',
        [
          '-NoProfile',
          '-NonInteractive',
          '-Command',
          r'$ErrorActionPreference = "Stop"; New-Item -ItemType Junction -Path $env:LOCUS_JUNCTION_TEST_LINK -Target $env:LOCUS_JUNCTION_TEST_TARGET | Out-Null',
        ],
        environment: {
          'LOCUS_JUNCTION_TEST_LINK': linkPath,
          'LOCUS_JUNCTION_TEST_TARGET': outside.absolute.path,
        },
      );
      expect(created.exitCode, 0, reason: '${created.stderr}');
      final link = Link(linkPath);
      addTearDown(link.delete);
      final marker = p.join(link.path, 'planner.ready');
      expect(
        await Directory(p.dirname(marker)).resolveSymbolicLinks(),
        await outside.resolveSymbolicLinks(),
      );
      expect(DatabaseSecurity.smokeReadyFile(marker), isNull);
    },
    skip: !Platform.isWindows,
  );
}
