import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/services/attachments/attachment_crypto.dart';
import 'package:locus_planner/core/services/attachments/attachment_service.dart';
import 'package:locus_planner/core/services/attachments/attachment_store.dart';
import 'package:locus_planner/core/services/lan_sync_server.dart';
import 'package:locus_planner/core/services/sync_tls.dart';

import 'package:locus_planner/core/utils/app_clock.dart';

import 'helpers/test_tls_identity.dart';

class _ControlledReads extends AttachmentStore {
  _ControlledReads({required super.root, required super.crypto});

  final firstRead = Completer<void>();
  final secondRead = Completer<void>();
  final firstResult = Completer<Uint8List>();
  final secondResult = Completer<Uint8List>();
  bool controlled = false;
  int _readCount = 0;

  @override
  Future<Uint8List> readBytes(String sha256Hex) {
    if (!controlled) return super.readBytes(sha256Hex);
    switch (++_readCount) {
      case 1:
        firstRead.complete();
        return firstResult.future;
      case 2:
        secondRead.complete();
        return secondResult.future;
      default:
        return super.readBytes(sha256Hex);
    }
  }
}

void main() {
  late AppDatabase database;
  late _ControlledReads store;
  late Directory root;
  late LanSyncServer server;
  late HttpClient client;
  late Uri base;
  late String token;

  setUp(() async {
    database = AppDatabase.forTesting(NativeDatabase.memory());
    root = await Directory.systemTemp.createTemp('locus-blob-server-');
    store = _ControlledReads(
      root: root,
      crypto: AttachmentCrypto(
        Uint8List.fromList(List.generate(32, (index) => index + 1)),
      ),
    );
    await store.ensureLayout();
    server = LanSyncServer(
      database,
      listenPort: 0,
      discoveryPort: null,
      identityLoader: () async => testTlsIdentity,
      blobStoreLoader: () async => store,
    );
    await server.start();
    base = Uri.parse('https://127.0.0.1:${server.boundPort}');
    client = pinnedSyncHttpClient(testTlsFingerprint);

    final pair = await _jsonRequest(
      client,
      base.resolve('/api/v1/pairing/exchange'),
      'POST',
      body: {
        'code': server.pairingCode,
        'deviceId': 'phone-blob-test',
        'name': 'Phone',
      },
      token: null,
    );
    token = pair['body']['token'] as String;
  });

  tearDown(() async {
    client.close(force: true);
    await server.stop();
    await database.close();
    await root.delete(recursive: true);
  });

  test('status advertises attachments and the blob cap', () async {
    final response = await _jsonRequest(
      client,
      base.resolve('/api/v1/status'),
      'GET',
      token: token,
    );
    expect(response['status'], HttpStatus.ok);
    expect(response['body']['features'], contains('attachments-v1'));
    expect(response['body']['maxBlobBytes'], LanSyncServer.maxBlobBytes);
    expect(response['body']['blobsAvailable'], isTrue);
  });

  test('missing, upload and range download round-trip', () async {
    final bytes = Uint8List.fromList(utf8.encode('hello attachment'));
    final hash = sha256.convert(bytes).toString();

    final missing = await _jsonRequest(
      client,
      base.resolve('/api/v1/blobs/missing'),
      'POST',
      body: {
        'hashes': [hash, 'a' * 64],
      },
      token: token,
    );
    expect(missing['status'], HttpStatus.ok);
    expect(missing['body']['missing'], [hash, 'a' * 64]);

    final put = await client.openUrl(
      'PUT',
      base.resolve('/api/v1/blobs/$hash'),
    );
    put.headers
      ..contentType = ContentType.binary
      ..contentLength = bytes.length
      ..set(HttpHeaders.authorizationHeader, 'Bearer $token');
    put.add(bytes);
    final putResponse = await put.close();
    await putResponse.drain<void>();
    expect(putResponse.statusCode, HttpStatus.ok);
    expect(await store.hasBlob(hash), isTrue);
    final proof = await _jsonRequest(
      client,
      base.resolve('/api/v1/blobs/missing'),
      'POST',
      body: {
        'hashes': [hash],
        'verifyForEviction': true,
      },
      token: token,
    );
    expect(proof['status'], HttpStatus.ok);
    expect(
      proof['body']['verifiedForEviction'],
      isNull,
      reason: 'Unlinked uploads expire',
    );

    final get = await client.openUrl(
      'GET',
      base.resolve('/api/v1/blobs/$hash'),
    );
    get.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    final getResponse = await get.close();
    final body = await getResponse.fold<List<int>>(
      <int>[],
      (all, chunk) => all..addAll(chunk),
    );
    expect(getResponse.statusCode, HttpStatus.ok);
    expect(body, bytes);
    expect(getResponse.headers.value('accept-ranges'), 'bytes');

    final range = await client.openUrl(
      'GET',
      base.resolve('/api/v1/blobs/$hash'),
    );
    range.headers
      ..set(HttpHeaders.authorizationHeader, 'Bearer $token')
      ..set(HttpHeaders.rangeHeader, 'bytes=6-15');
    final rangeResponse = await range.close();
    final rangeBody = await rangeResponse.fold<List<int>>(
      <int>[],
      (all, chunk) => all..addAll(chunk),
    );
    expect(rangeResponse.statusCode, HttpStatus.partialContent);
    expect(
      rangeResponse.headers.value(HttpHeaders.contentRangeHeader),
      'bytes 6-15/${bytes.length}',
    );
    expect(rangeBody, bytes.sublist(6, 16));
  });

  test(
    'an upload interrupted before linking survives restart then expires',
    () async {
      final bytes = utf8.encode('pending link');
      final hash = sha256.convert(bytes).toString();
      final put = await client.openUrl(
        'PUT',
        base.resolve('/api/v1/blobs/$hash'),
      );
      put.headers
        ..contentType = ContentType.binary
        ..contentLength = bytes.length
        ..set(HttpHeaders.authorizationHeader, 'Bearer $token');
      put.add(bytes);
      final response = await put.close();
      await response.drain<void>();
      expect(response.statusCode, HttpStatus.ok);
      final clock = AppClock.now;
      addTearDown(() => AppClock.now = clock);
      final service = AttachmentService(database, store);
      AppClock.now = () => clock().add(const Duration(hours: 2));
      await service.initialize();
      expect(await store.readBytes(hash), bytes);
      AppClock.now = () => clock().add(const Duration(days: 8));
      await service.initialize();
      expect(await store.hasBlob(hash), isFalse);
      expect(await database.select(database.attachmentBlobs).get(), isEmpty);
    },
  );

  test('an upload whose hash does not match is rejected', () async {
    final bytes = Uint8List.fromList(utf8.encode('actual bytes'));
    final wrongHash = 'b' * 64;
    final put = await client.openUrl(
      'PUT',
      base.resolve('/api/v1/blobs/$wrongHash'),
    );
    put.headers
      ..contentType = ContentType.binary
      ..contentLength = bytes.length
      ..set(HttpHeaders.authorizationHeader, 'Bearer $token');
    put.add(bytes);
    final response = await put.close();
    await response.drain<void>();
    expect(response.statusCode, 422);
    expect(await store.hasBlob(wrongHash), isFalse);
  });

  test('blob routes require the bearer token', () async {
    final response = await _jsonRequest(
      client,
      base.resolve('/api/v1/blobs/${'c' * 64}'),
      'GET',
      token: null,
    );
    expect(response['status'], HttpStatus.unauthorized);
  });

  test('a failed attachment response releases its download slot', () async {
    store.controlled = true;
    // JSON also makes the successful fixture readable by the shared request helper.
    final payload = Uint8List.fromList(utf8.encode('{"fixture":true}'));
    final blob = await store.putBytes(payload);
    final target = base.resolve('/api/v1/blobs/$blob');
    Future<Map<String, dynamic>> download() =>
        _jsonRequest(client, target, 'GET', token: token);
    final first = download();
    final second = download();
    try {
      await Future.wait([store.firstRead.future, store.secondRead.future]);
      final busy = await download();
      expect(busy['status'], HttpStatus.tooManyRequests);
      expect(busy['body']['error'], 'too_many_downloads');
      store.firstResult.completeError(
        const SocketException('fixture disconnect'),
      );
      expect(
        (await Future.any([first, second]))['status'],
        HttpStatus.internalServerError,
      );
      expect((await download())['status'], HttpStatus.ok);
    } finally {
      if (!store.firstResult.isCompleted) store.firstResult.complete(payload);
      store.secondResult.complete(payload);
      await Future.wait([first, second]);
    }
  });

  test(
    'cancelling an attachment download leaves room for another download',
    () async {
      store.controlled = true;
      final payload = Uint8List.fromList(utf8.encode('{"fixture":true}'));
      final hash = await store.putBytes(payload);
      final url = base.resolve('/api/v1/blobs/$hash');
      final cancellingClient = pinnedSyncHttpClient(testTlsFingerprint);
      addTearDown(() => cancellingClient.close(force: true));
      final first = _jsonRequest(cancellingClient, url, 'GET', token: token);
      final cancellation = expectLater(
        first,
        throwsA(anyOf(isA<HttpException>(), isA<SocketException>())),
      );
      Future<Map<String, dynamic>> download() =>
          _jsonRequest(client, url, 'GET', token: token);
      final second = download();
      try {
        await Future.wait([store.firstRead.future, store.secondRead.future]);
        cancellingClient.close(force: true);
        await cancellation;
        store.firstResult.complete(payload);

        // The other transfer still owns its slot. Give the cancelled response
        // time to finish its server-side cleanup before checking availability.
        var next = await download();
        for (var i = 0; i < 20 && next['status'] == 429; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          next = await download();
        }
        expect(next['status'], HttpStatus.ok);
        expect(next['body']['fixture'], isTrue);
      } finally {
        if (!store.firstResult.isCompleted) store.firstResult.complete(payload);
        store.secondResult.complete(payload);
        await second;
      }
    },
  );
}

Future<Map<String, dynamic>> _jsonRequest(
  HttpClient client,
  Uri uri,
  String method, {
  Map<String, dynamic>? body,
  String? token,
}) async {
  final request = await client.openUrl(method, uri);
  if (body != null) request.headers.contentType = ContentType.json;
  if (token != null) {
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
  }
  if (body != null) request.write(jsonEncode(body));
  final response = await request.close();
  final text = await response.transform(utf8.decoder).join();
  return {
    'status': response.statusCode,
    'body': text.isEmpty ? <String, dynamic>{} : jsonDecode(text),
  };
}
