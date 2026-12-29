import 'dart:convert';
import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/security/protected_credentials.dart';
import 'package:locus_planner/core/security/windows_dpapi_store.dart';
import 'package:locus_planner/core/services/attachments/attachment_key_store.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory root;
  late File legacy;
  late ProtectedCredentials storage;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('locus-credential-');
    legacy = File(p.join(root.path, 'legacy.dat'));
    storage = ProtectedCredentials(directory: root, legacy: legacy);
  });
  tearDown(() => root.delete(recursive: true));

  test('existing sealed files prevent key regeneration', () async {
    FlutterSecureStorage.setMockInitialValues({});
    final store = SecureAttachmentKeyStore(
      storage: const FlutterSecureStorage(),
      root: root,
    );
    await File(
      p.join(root.path, 'attachments', 'ab', 'blob'),
    ).create(recursive: true);
    await expectLater(
      store.loadOrCreate(),
      throwsA(isA<AttachmentKeyException>()),
    );
    expect(await store.read(), isNull);
  });
  group('Windows credential protection', () {
    test(
      'damaged legacy storage is preserved and never treated as unset',
      () async {
        await legacy.writeAsBytes([1, 2, 3]);
        await expectLater(storage.read(key: 'lock'), throwsA(anything));
        expect(await legacy.readAsBytes(), [1, 2, 3]);
      },
    );
    test(
      'migration keeps unrelated entries and detects a missing record',
      () async {
        expect(await storage.read(key: 'lock'), isNull);
        await legacy.writeAsBytes(
          WindowsDpapiStore.protect(
            jsonEncode({'lock': 'set', 'other': 'kept'}),
          ),
        );
        expect(await storage.read(key: 'lock'), 'set');
        expect(
          jsonDecode(WindowsDpapiStore.unprotect(await legacy.readAsBytes())),
          {'other': 'kept'},
        );
        final record = await root
            .list(recursive: true)
            .firstWhere((f) => f.path.endsWith('.credential'));
        await record.delete();
        await expectLater(storage.read(key: 'lock'), throwsStateError);
      },
    );
    test('explicit deletion does not restore stale values', () async {
      await storage.write(key: 'lock', value: 'set');
      await storage.delete(key: 'lock');
      await legacy.writeAsBytes(
        WindowsDpapiStore.protect(jsonEncode({'lock': 'obsolete'})),
      );
      expect(await storage.read(key: 'lock'), isNull);
    });
  }, skip: !Platform.isWindows);
}
