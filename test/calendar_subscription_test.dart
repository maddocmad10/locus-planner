import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:locus_planner/core/db/app_database.dart';
import 'package:locus_planner/core/services/calendar_subscription_service.dart';
import 'package:locus_planner/core/utils/app_clock.dart';

String _calendar(String body) =>
    'BEGIN:VCALENDAR\nVERSION:2.0\n${body}END:VCALENDAR\n';

String _event({
  required String uid,
  required String summary,
  required String start,
  String? end,
  String? status,
  String? rrule,
}) =>
    'BEGIN:VEVENT\n'
    'UID:$uid\n'
    'SUMMARY:$summary\n'
    'DTSTART:$start\n'
    '${end == null ? '' : 'DTEND:$end\n'}'
    '${status == null ? '' : 'STATUS:$status\n'}'
    '${rrule == null ? '' : 'RRULE:$rrule\n'}'
    'END:VEVENT\n';

class _FakeSecrets extends CalendarSecretStore {
  final Map<String, String> values = {};

  @override
  Future<void> write(String ref, String value) async => values[ref] = value;

  @override
  Future<String?> read(String ref) async => values[ref];

  @override
  Future<void> delete(String ref) async => values.remove(ref);
}

void main() {
  late AppDatabase db;
  late _FakeSecrets secrets;
  late CalendarFeedFetcher fetcher;
  late CalendarFetchResult next;
  late CalendarSubscriptionService service;

  late DateTime now;
  setUp(() {
    final clock = AppClock.now;
    addTearDown(() => AppClock.now = clock);
    now = DateTime(2026, 12, 15);
    AppClock.now = () => now;
    db = AppDatabase.forTesting(NativeDatabase.memory());
    secrets = _FakeSecrets();
    next = CalendarFetchResult(
      statusCode: 200,
      body:
          'BEGIN:VCALENDAR\n'
          'BEGIN:VEVENT\n'
          'UID:meeting-1\n'
          'DTSTART:20261201T090000\n'
          'DTEND:20261201T100000\n'
          'SUMMARY:Team meeting\n'
          'END:VEVENT\n'
          'END:VCALENDAR\n',
      etag: '"v1"',
    );
    fetcher = (uri, {etag, lastModified}) async => next;
    service = CalendarSubscriptionService(
      db,
      fetcher: fetcher,
      secrets: secrets,
    );
  });
  tearDown(() => db.close());

  for (final kind in [
    'bad boundary',
    'nested',
    'duplicate DTSTART',
    'no UID on override',
  ]) {
    test('invalid $kind feed must not publish a fresh generation', () async {
      final source = await service.addSource(
        label: 'A',
        url: Uri.parse('https://example.com/a'),
      );
      final old = next.body;
      final bad = switch (kind) {
        'bad boundary' =>
          old
              .replaceAll('BEGIN:VEVENT', 'BEGIN :VEVENT')
              .replaceAll('END:VEVENT', 'END :VEVENT'),
        'nested' =>
          old
              .replaceAll('BEGIN:VEVENT', 'BEGIN:VEVENT\nBEGIN:VEVENT')
              .replaceAll('END:VEVENT', 'END:VEVENT\nEND:VEVENT'),
        'duplicate DTSTART' => old.replaceAll(
          'DTSTART:',
          'DTSTART:20261101T090000\nDTSTART:',
        ),
        _ => old.replaceAll('UID:meeting-1', 'RECURRENCE-ID:20261201T090000'),
      };
      next = CalendarFetchResult(statusCode: 200, body: bad, etag: '"bad"');
      await expectLater(service.refresh(source.id), throwsFormatException);
      final retained = (await service.sources()).single;
      expect(retained.etag, '"v1"');
      expect(retained.lastSuccess, source.lastSuccess);
      final rows = await service.occurrencesBetween(
        DateTime(2026, 12, 1),
        DateTime(2026, 12, 2),
      );
      expect(rows.single.title, 'Team meeting');
    });
  }
  test('malformed component cannot erase feed', () async {
    final source = await service.addSource(
      label: 'A',
      url: Uri.parse('https://example.com/a'),
    );
    next = CalendarFetchResult(
      statusCode: 200,
      body: next.body.replaceAll('BEGIN:VEVENT', 'BEGIN: VEVENT'),
    );
    await expectLater(service.refresh(source.id), throwsFormatException);
    final rows = await service.occurrencesBetween(
      DateTime(2026, 12, 1),
      DateTime(2026, 12, 2),
    );

    expect(rows, hasLength(1));
  });
  test('generated nonexistent times do not consume COUNT', () async {
    now = DateTime(2027, 3, 10);
    next = CalendarFetchResult(
      statusCode: 200,
      body: _calendar(
        'BEGIN:VEVENT\nUID:dst\nSUMMARY:DST\nDTSTART;TZID=America/New_York:20270313T023000\nRRULE:FREQ=DAILY;COUNT=3\nEND:VEVENT\n',
      ),
    );
    await service.addSource(
      label: 'A',
      url: Uri.parse('https://example.com/a'),
    );
    final rows = await service.occurrencesBetween(
      DateTime(2027, 3, 12),
      DateTime(2027, 3, 17),
    );

    expect(rows.map((r) => r.start!.toUtc().day), [13, 15, 16]);
  });

  test(
    'stores the URL only in the secret store and caches occurrences',
    () async {
      final source = await service.addSource(
        label: 'Work',
        url: Uri.parse('https://example.com/team.ics?token=secret'),
      );
      expect(source.lastSuccess, isNotNull);
      expect(secrets.values.values.single, contains('token=secret'));
      final rows = await db
          .customSelect('SELECT * FROM calendar_sources')
          .get();
      expect(rows.single.read<String>('secret_ref'), isNot(contains('token')));
      final occurrences = await service.occurrencesBetween(
        DateTime(2026, 12, 1),
        DateTime(2026, 12, 1),
      );
      expect(occurrences.single.title, 'Team meeting');
      expect(occurrences.single.allDay, isFalse);
      expect(occurrences.single.start, DateTime(2026, 12, 1, 9));
    },
  );

  test('a 304 keeps the cached window and refreshes the check time', () async {
    await service.addSource(
      label: 'Work',
      url: Uri.parse('https://example.com/team.ics'),
    );
    next = const CalendarFetchResult(statusCode: 304, body: '');
    final source = await service.refresh((await service.sources()).single.id);
    expect(source.lastSuccess, isNotNull);
    expect(
      await service.occurrencesBetween(
        DateTime(2026, 12, 1),
        DateTime(2026, 12, 1),
      ),
      hasLength(1),
    );
  });

  test(
    'a failed refresh keeps the last valid calendar and records the error',
    () async {
      final source = await service.addSource(
        label: 'Work',
        url: Uri.parse('https://example.com/team.ics'),
      );
      next = const CalendarFetchResult(statusCode: 500, body: 'nope');
      await expectLater(service.refresh(source.id), throwsStateError);
      final after = (await service.sources()).single;
      expect(after.lastError, 'http_500');
      expect(
        await service.occurrencesBetween(
          DateTime(2026, 12, 1),
          DateTime(2026, 12, 1),
        ),
        hasLength(1),
      );
    },
  );

  test('a successful refresh replaces the window without duplicates', () async {
    final source = await service.addSource(
      label: 'Work',
      url: Uri.parse('https://example.com/team.ics'),
    );
    next = CalendarFetchResult(
      statusCode: 200,
      body:
          'BEGIN:VCALENDAR\n'
          'BEGIN:VEVENT\n'
          'UID:meeting-1\n'
          'DTSTART:20261202T090000\n'
          'DTEND:20261202T100000\n'
          'SUMMARY:Moved meeting\n'
          'END:VEVENT\n'
          'END:VCALENDAR\n',
      etag: '"v2"',
    );
    await service.refresh(source.id);
    final rows = await db
        .customSelect('SELECT * FROM calendar_occurrences')
        .get();
    expect(rows, hasLength(1));
    expect(rows.single.read<String>('title'), 'Moved meeting');
  });

  test('a valid empty feed replaces the last generation', () async {
    final source = await service.addSource(
      label: 'Work',
      url: Uri.parse('https://example.com/team.ics'),
    );
    next = const CalendarFetchResult(
      statusCode: 200,
      body: 'BEGIN:VCALENDAR\nVERSION:2.0\nEND:VCALENDAR\n',
    );
    await service.refresh(source.id);
    expect(
      await service.occurrencesBetween(
        DateTime(2026, 12, 1),
        DateTime(2026, 12, 1),
      ),
      isEmpty,
    );
  });

  test('a 304 advances last success to the actual check time', () async {
    final source = await service.addSource(
      label: 'Work',
      url: Uri.parse('https://example.com/team.ics'),
    );
    final before = (await service.sources()).single.lastSuccess!;
    now = now.add(const Duration(minutes: 1));
    next = const CalendarFetchResult(statusCode: 304, body: '');
    await service.refresh(source.id);
    final after = (await service.sources()).single.lastSuccess!;
    expect(after.isAfter(before), isTrue);
    expect(after.difference(before), greaterThan(Duration.zero));
  });

  test('an unsupported partial response keeps the previous calendar', () async {
    final source = await service.addSource(
      label: 'Work',
      url: Uri.parse('https://example.com/team.ics'),
    );
    next = const CalendarFetchResult(
      statusCode: 200,
      body:
          'BEGIN:VCALENDAR\n'
          'BEGIN:VEVENT\n'
          'UID:broken\n'
          'SUMMARY:No start\n'
          'END:VEVENT\n'
          'END:VCALENDAR\n',
    );
    await expectLater(service.refresh(source.id), throwsA(anything));
    expect(
      (await service.sources()).single.lastError,
      'unsupported_partial_feed',
    );
    expect(
      await service.occurrencesBetween(
        DateTime(2026, 12, 1),
        DateTime(2026, 12, 1),
      ),
      hasLength(1),
    );
  });

  test('disconnect clears only that source cache and its secret', () async {
    final source = await service.addSource(
      label: 'Work',
      url: Uri.parse('https://example.com/team.ics'),
    );
    await service.disconnect(source.id);
    expect(await service.sources(), isEmpty);
    expect(secrets.values, isEmpty);
    expect(
      (await db.customSelect('SELECT * FROM calendar_occurrences').get()),
      isEmpty,
    );
  });

  test(
    'failed initial refresh removes the source and its credential',
    () async {
      next = const CalendarFetchResult(statusCode: 503, body: '');
      for (var i = 0; i < 2; i++) {
        await expectLater(
          service.addSource(
            label: 'Team',
            url: Uri.parse('https://example.org/team.ics'),
          ),
          throwsStateError,
        );
        expect(await service.sources(), isEmpty);
        expect(secrets.values, isEmpty);
      }
    },
  );

  test('a 200 without validators retires both previous validators', () async {
    final initial = CalendarFetchResult(
      statusCode: 200,
      body: next.body,
      etag: '"v1"',
      lastModified: 'Tue, 01 Dec 2026 10:00:00 GMT',
    );
    next = initial;
    final source = await service.addSource(
      label: 'Team',
      url: Uri.parse('https://example.org/team.ics'),
    );
    next = CalendarFetchResult(statusCode: 200, body: _calendar(''));
    await service.refresh(source.id);
    final restored = CalendarSubscriptionService(
      db,
      secrets: secrets,
      fetcher: (uri, {etag, lastModified}) async {
        expect(etag, isNull);
        expect(lastModified, isNull);
        return initial;
      },
    );
    await restored.refresh(source.id);
    expect(
      await service.occurrencesBetween(
        DateTime(2026, 12, 1),
        DateTime(2026, 12, 1),
      ),
      hasLength(1),
    );
  });

  test('non-HTTPS subscriptions are refused', () async {
    await expectLater(
      service.addSource(
        label: 'Plain',
        url: Uri.parse('http://example.com/team.ics'),
      ),
      throwsFormatException,
    );
  });

  test(
    'a complete response publishes every meeting and advances metadata',
    () async {
      final source = await service.addSource(
        label: 'Work',
        url: Uri.parse('https://example.com/team.ics'),
      );
      final before = (await service.sources()).single;
      next = CalendarFetchResult(
        statusCode: 200,
        body: _calendar(
          _event(
                uid: 'meeting-1',
                summary: 'Team meeting',
                start: '20261201T090000',
                end: '20261201T100000',
              ) +
              _event(
                uid: 'meeting-2',
                summary: 'Second meeting',
                start: '20261201T140000',
                end: '20261201T150000',
              ),
        ),
        etag: '"v2"',
        lastModified: 'Tue, 01 Dec 2026 10:00:00 GMT',
      );

      final after = await service.refresh(source.id);
      final occurrences = await service.occurrencesBetween(
        DateTime(2026, 12, 1),
        DateTime(2026, 12, 1),
      );

      expect(
        occurrences.map((occurrence) => occurrence.title).toList()..sort(),
        ['Second meeting', 'Team meeting'],
      );
      expect(after.cacheRevision, before.cacheRevision + 1);
      expect(after.etag, '"v2"');
      expect(after.lastModified, 'Tue, 01 Dec 2026 10:00:00 GMT');
      expect(after.lastError, isNull);
      expect(after.lastSuccess, isNotNull);
      expect(after.coverageStart, isNotNull);
      expect(after.coverageEnd!.isAfter(after.coverageStart!), isTrue);
    },
  );

  test(
    'truncated feeds keep last good rows, validators and generation',
    () async {
      final source = await service.addSource(
        label: 'Work',
        url: Uri.parse('https://example.com/team.ics'),
      );
      final before = (await service.sources()).single;
      final cases = <String, String>{
        'EOF after BEGIN:VCALENDAR': 'BEGIN:VCALENDAR\nVERSION:2.0\n',
        'EOF inside the first event':
            'BEGIN:VCALENDAR\nVERSION:2.0\n'
            'BEGIN:VEVENT\n'
            'UID:meeting-1\n'
            'SUMMARY:Team meeting\n'
            'DTSTART:20261201T090000\n',
        'EOF after one complete event with a second truncated': _calendar(
          '${_event(uid: 'meeting-1', summary: 'Team meeting', start: '20261201T090000')}BEGIN:VEVENT\nUID:meeting-2\nSUMMARY:Second\n',
        ),
      };

      var index = 0;
      for (final entry in cases.entries) {
        next = CalendarFetchResult(
          statusCode: 200,
          body: entry.value,
          etag: '"truncated-${index++}"',
        );
        await expectLater(
          service.refresh(source.id),
          throwsA(isA<FormatException>()),
          reason: entry.key,
        );
        final after = (await service.sources()).single;
        expect(after.lastError, 'truncated_feed', reason: entry.key);
        expect(after.cacheRevision, before.cacheRevision, reason: entry.key);
        expect(after.etag, before.etag, reason: entry.key);
        expect(after.lastModified, before.lastModified, reason: entry.key);
        expect(after.coverageStart, before.coverageStart, reason: entry.key);
        expect(after.coverageEnd, before.coverageEnd, reason: entry.key);
        expect(after.lastSuccess, before.lastSuccess, reason: entry.key);
        expect(
          await service.occurrencesBetween(
            DateTime(2026, 12, 1),
            DateTime(2026, 12, 1),
          ),
          hasLength(1),
          reason: entry.key,
        );
      }
    },
  );

  test(
    'a valid empty document replaces rows, coverage and validators',
    () async {
      final source = await service.addSource(
        label: 'Work',
        url: Uri.parse('https://example.com/team.ics'),
      );
      final before = (await service.sources()).single;
      next = CalendarFetchResult(
        statusCode: 200,
        body: _calendar(''),
        etag: '"empty"',
        lastModified: 'Wed, 02 Dec 2026 10:00:00 GMT',
      );

      final after = await service.refresh(source.id);

      expect(
        await service.occurrencesBetween(
          DateTime(2026, 12, 1),
          DateTime(2026, 12, 1),
        ),
        isEmpty,
      );
      expect(after.cacheRevision, before.cacheRevision + 1);
      expect(after.etag, '"empty"');
      expect(after.lastModified, 'Wed, 02 Dec 2026 10:00:00 GMT');
      expect(after.lastError, isNull);
      expect(after.coverageStart, isNotNull);
      expect(after.coverageEnd, isNotNull);
    },
  );

  test('a cancelled event is removed from the cache', () async {
    final source = await service.addSource(
      label: 'Work',
      url: Uri.parse('https://example.com/team.ics'),
    );
    next = CalendarFetchResult(
      statusCode: 200,
      body: _calendar(
        _event(
          uid: 'meeting-1',
          summary: 'Team meeting',
          start: '20261201T090000',
          status: 'CANCELLED',
        ),
      ),
      etag: '"cancelled"',
    );

    final after = await service.refresh(source.id);

    expect(
      await service.occurrencesBetween(
        DateTime(2026, 12, 1),
        DateTime(2026, 12, 1),
      ),
      isEmpty,
    );
    expect(after.lastError, isNull);
    expect(after.cacheRevision, greaterThan(0));
  });

  test(
    'an unsupported recurring series keeps the previous generation',
    () async {
      final source = await service.addSource(
        label: 'Work',
        url: Uri.parse('https://example.com/team.ics'),
      );
      final before = (await service.sources()).single;
      next = CalendarFetchResult(
        statusCode: 200,
        body: _calendar(
          _event(
            uid: 'odd-series',
            summary: 'Odd series',
            start: '20261201T090000',
            rrule: 'FREQ=WEEKLY;BYDAY=MO,WE',
          ),
        ),
        etag: '"odd"',
      );

      await expectLater(service.refresh(source.id), throwsStateError);

      final after = (await service.sources()).single;
      expect(after.lastError, 'unsupported_partial_feed');
      expect(after.cacheRevision, before.cacheRevision);
      expect(after.etag, before.etag);
      expect(after.lastModified, before.lastModified);
      expect(after.coverageStart, before.coverageStart);
      expect(after.coverageEnd, before.coverageEnd);
      expect(after.lastSuccess, before.lastSuccess);
      expect(
        await service.occurrencesBetween(
          DateTime(2026, 12, 1),
          DateTime(2026, 12, 1),
        ),
        hasLength(1),
      );
    },
  );

  test('a 304 within coverage keeps rows, validators and generation', () async {
    final source = await service.addSource(
      label: 'Work',
      url: Uri.parse('https://example.com/team.ics'),
    );
    final before = (await service.sources()).single;
    next = const CalendarFetchResult(statusCode: 304, body: '');

    final after = await service.refresh(source.id);

    expect(after.cacheRevision, before.cacheRevision);
    expect(after.etag, before.etag);
    expect(after.lastModified, before.lastModified);
    expect(after.coverageStart, before.coverageStart);
    expect(after.coverageEnd, before.coverageEnd);
    expect(after.lastError, isNull);
    expect(after.lastSuccess!.isBefore(before.lastSuccess!), isFalse);
    expect(
      await service.occurrencesBetween(
        DateTime(2026, 12, 1),
        DateTime(2026, 12, 1),
      ),
      hasLength(1),
    );
  });

  test(
    'a 304 that cannot cover the window forces an unconditional fetch',
    () async {
      final source = await service.addSource(
        label: 'Work',
        url: Uri.parse('https://example.com/team.ics'),
      );
      final now = AppClock.now();
      await db.customStatement(
        'UPDATE calendar_sources SET coverage_start_ms = ?, '
        'coverage_end_ms = ? WHERE id = ?',
        [
          now.subtract(const Duration(days: 5)).millisecondsSinceEpoch,
          now.add(const Duration(days: 5)).millisecondsSinceEpoch,
          source.id,
        ],
      );
      var calls = 0;
      service = CalendarSubscriptionService(
        db,
        secrets: secrets,
        fetcher: (uri, {etag, lastModified}) async {
          calls++;
          if (etag != null) {
            return const CalendarFetchResult(statusCode: 304, body: '');
          }
          return CalendarFetchResult(
            statusCode: 200,
            body: _calendar(
              _event(
                    uid: 'meeting-1',
                    summary: 'Team meeting',
                    start: '20261201T090000',
                  ) +
                  _event(
                    uid: 'meeting-2',
                    summary: 'Second meeting',
                    start: '20261201T140000',
                  ),
            ),
            etag: '"fresh"',
            lastModified: 'Tue, 01 Dec 2026 10:00:00 GMT',
          );
        },
      );

      final after = await service.refresh(source.id);

      expect(calls, 2);
      expect(after.etag, '"fresh"');
      expect(after.cacheRevision, source.cacheRevision + 1);
      expect(
        await service.occurrencesBetween(
          DateTime(2026, 12, 1),
          DateTime(2026, 12, 1),
        ),
        hasLength(2),
      );
    },
  );

  test(
    'a late response cannot replace a newer generation or its validators',
    () async {
      final source = await service.addSource(
        label: 'Work',
        url: Uri.parse('https://example.com/team.ics'),
      );
      final pending = <Completer<CalendarFetchResult>>[];
      service = CalendarSubscriptionService(
        db,
        secrets: secrets,
        fetcher: (uri, {etag, lastModified}) {
          final completer = Completer<CalendarFetchResult>();
          pending.add(completer);
          return completer.future;
        },
      );

      final late = service.refresh(source.id);
      while (pending.isEmpty) {
        await Future<void>.delayed(Duration.zero);
      }
      final newer = service.refresh(source.id);
      while (pending.length < 2) {
        await Future<void>.delayed(Duration.zero);
      }

      pending[1].complete(
        CalendarFetchResult(
          statusCode: 200,
          body: _calendar(
            _event(
              uid: 'newer',
              summary: 'Newer meeting',
              start: '20261201T140000',
            ),
          ),
          etag: '"newer"',
          lastModified: 'Tue, 01 Dec 2026 14:00:00 GMT',
        ),
      );
      await newer;
      pending[0].complete(
        CalendarFetchResult(
          statusCode: 200,
          body: _calendar(
            _event(
              uid: 'late',
              summary: 'Late meeting',
              start: '20261201T090000',
            ),
          ),
          etag: '"late"',
        ),
      );
      await late;

      final after = (await service.sources()).single;
      expect(after.cacheRevision, source.cacheRevision + 1);
      expect(after.etag, '"newer"');
      expect(after.lastModified, 'Tue, 01 Dec 2026 14:00:00 GMT');
      expect(after.lastError, isNull);
      final occurrences = await service.occurrencesBetween(
        DateTime(2026, 12, 1),
        DateTime(2026, 12, 1),
      );
      expect(occurrences.single.title, 'Newer meeting');
    },
  );

  test('a published meeting is visible for today', () async {
    final original = AppClock.now;
    AppClock.now = () => DateTime(2026, 11, 22, 8);
    addTearDown(() => AppClock.now = original);
    next = CalendarFetchResult(
      statusCode: 200,
      body: _calendar(
        _event(
          uid: 'today',
          summary: 'Today meeting',
          start: '20261122T090000',
          end: '20261122T100000',
        ),
      ),
      etag: '"today"',
    );

    final source = await service.addSource(
      label: 'Work',
      url: Uri.parse('https://example.com/team.ics'),
    );
    final today = await service.occurrencesBetween(
      DateTime(2026, 11, 22),
      DateTime(2026, 11, 22),
    );

    expect(today.single.title, 'Today meeting');
    expect(today.single.sourceId, source.id);
  });
  test('redirect targets must still use HTTPS', () {
    final base = Uri.parse('https://example.com/feed.ics');
    CalendarSubscriptionService.requireSecureFeed(base.resolve('/next.ics'));
    expect(
      () => CalendarSubscriptionService.requireSecureFeed(
        base.resolve('http://example.com/feed.ics'),
      ),
      throwsFormatException,
    );
  });
  test('feed moves an old occurrence into the current window', () async {
    final clock = AppClock.now;
    addTearDown(() => AppClock.now = clock);
    AppClock.now = () => DateTime(2026, 12, 1);
    final series = _event(
      uid: 'shift',
      summary: 'series',
      start: '20261001T100000',
      rrule: 'FREQ=WEEKLY',
    );
    final moved = _event(
      uid: 'shift',
      summary: 'moved',
      start: '20261202T110000',
    ).replaceFirst('SUMMARY:', 'RECURRENCE-ID:20261001T100000\nSUMMARY:');
    next = CalendarFetchResult(
      statusCode: 200,
      body: _calendar(series + moved),
    );
    final source = await service.addSource(
      label: 'Work',
      url: Uri.parse('https://example.com/team.ics'),
    );
    expect(source.lastSuccess, isNotNull);
    final rows = await service.occurrencesBetween(
      DateTime(2026, 12, 2),
      DateTime(2026, 12, 2),
    );
    expect(rows.map((e) => e.title), contains('moved'));
  });
  test(
    'fall transition honors EXDATE in source zone and preserves UTC series',
    () async {
      final clock = AppClock.now;
      addTearDown(() => AppClock.now = clock);
      AppClock.now = () => DateTime(2026, 10, 20);
      final local =
          _event(
                uid: 'zone',
                summary: 'local',
                start: '20261026T090000',
                rrule: 'FREQ=WEEKLY;COUNT=3',
              )
              .replaceFirst('DTSTART:', 'DTSTART;TZID=America/New_York:')
              .replaceFirst(
                'END:VEVENT',
                'EXDATE;TZID=America/New_York:20261102T090000\nEND:VEVENT',
              );
      final utc = _event(
        uid: 'utc',
        summary: 'utc',
        start: '20261026T150000Z',
        rrule: 'FREQ=WEEKLY;COUNT=3',
      );
      next = CalendarFetchResult(statusCode: 200, body: _calendar(local + utc));
      final source = await service.addSource(
        label: 'Work',
        url: Uri.parse('https://example.com/team.ics'),
      );
      expect(source.lastSuccess, isNotNull);
      final rows = await service.occurrencesBetween(
        DateTime(2026, 10, 24),
        DateTime(2026, 11, 18),
      );
      expect(
        rows.where((e) => e.title == 'local').map((e) => e.start!.toUtc()),
        [DateTime.utc(2026, 10, 26, 13), DateTime.utc(2026, 11, 9, 14)],
      );
      expect(
        rows.where((e) => e.title == 'utc').map((e) => e.start!.toUtc().hour),
        [15, 15, 15],
      );
    },
  );
  test('New York weekly meeting stays 09 local across DST', () async {
    final clock = AppClock.now;
    addTearDown(() => AppClock.now = clock);
    AppClock.now = () => DateTime(2026, 3, 1);
    final series = _event(
      uid: 'zone',
      summary: 'series',
      start: '20260302T090000',
      rrule: 'FREQ=WEEKLY',
    ).replaceFirst('DTSTART:', 'DTSTART;TZID=America/New_York:');
    next = CalendarFetchResult(statusCode: 200, body: _calendar(series));
    final source = await service.addSource(
      label: 'Work',
      url: Uri.parse('https://example.com/team.ics'),
    );
    expect(source.lastSuccess, isNotNull);
    final rows = await service.occurrencesBetween(
      DateTime(2026, 3, 1),
      DateTime(2026, 3, 10),
    );
    expect(rows.map((e) => e.start!.toUtc()).toList(), [
      DateTime.utc(2026, 3, 2, 14),
      DateTime.utc(2026, 3, 9, 13),
    ]);
  });

  group('external recurrence sets', () {
    setUp(() {
      final clock = AppClock.now;
      addTearDown(() => AppClock.now = clock);
      AppClock.now = () => DateTime(2027, 1, 20);
    });
    Future<CalendarSource> publish(String events) async {
      next = CalendarFetchResult(
        statusCode: 200,
        body: _calendar(events),
        etag: 'original',
      );
      final source = await service.addSource(
        label: 'Work',
        url: Uri.parse('https://example.com/team.ics'),
      );
      expect(source.lastSuccess, isNotNull);
      return source;
    }

    Future<List<DateTime>> starts() async {
      final rows = await service.occurrencesBetween(
        DateTime(2027, 1, 20),
        DateTime(2027, 6, 15),
      );
      return rows.map((r) => r.start!).toList();
    }

    String series([String? rule]) => _event(
      uid: 'series',
      summary: 'Example',
      start: '20270131T090000',
      rrule: rule,
    );

    test(
      'RDATE, EXDATE and moved occurrences use exact original starts',
      () async {
        final master = series().replaceFirst(
          'END:VEVENT',
          'RDATE:20270131T090000,20270210T090000,20270210T100000,20270211T100000\n'
              'EXDATE:20270210T100000\nEND:VEVENT',
        );
        final moved = _event(
          uid: 'series',
          summary: 'moved',
          start: '20270212T130000',
        ).replaceFirst('SUMMARY:', 'RECURRENCE-ID:20270211T100000\nSUMMARY:');
        await publish(master + moved);
        expect(await starts(), [
          DateTime(2027, 1, 31, 9),
          DateTime(2027, 2, 10, 9),
          DateTime(2027, 2, 12, 13),
        ]);
      },
    );

    test('short months do not consume external COUNT', () async {
      await publish(series('FREQ=MONTHLY;COUNT=3'));
      expect(await starts(), [
        DateTime(2027, 1, 31, 9),
        DateTime(2027, 3, 31, 9),
        DateTime(2027, 5, 31, 9),
      ]);
    });

    test(
      'month end RDATE is additive and excluded dates still consume COUNT',
      () async {
        await publish(
          series('FREQ=MONTHLY;BYMONTHDAY=31;COUNT=2').replaceFirst(
            'END:VEVENT',
            'RDATE:20270228T090000\nEXDATE:20270331T090000\nEND:VEVENT',
          ),
        );
        expect(await starts(), [
          DateTime(2027, 1, 31, 9),
          DateTime(2027, 2, 28, 9),
        ]);
      },
    );

    test('unsupported selectors preserve the last complete calendar', () async {
      final source = await publish(series());
      for (final rule in [
        'FREQ=DAILY;BYDAY=MO,WE,FR;COUNT=3',
        'FREQ=MONTHLY;BYMONTHDAY=1,31',
        'FREQ=DAILY;BYHOUR=12',
        'FREQ=WEEKLY;COUNT=0',
      ]) {
        next = CalendarFetchResult(
          statusCode: 200,
          body: _calendar(series(rule)),
          etag: 'replacement',
        );
        await expectLater(
          service.refresh(source.id),
          throwsStateError,
          reason: rule,
        );
        final current = (await service.sources()).single;
        expect(current.lastError, 'unsupported_partial_feed');
        expect(current.cacheRevision, source.cacheRevision);
        expect(current.etag, 'original');
        expect(await starts(), [DateTime(2027, 1, 31, 9)]);
      }
    });

    test(
      'a timed event ending at midnight is absent on the next day',
      () async {
        await publish(
          _event(
            uid: 'evening',
            summary: 'Evening',
            start: '20270201T230000',
            end: '20270202T000000',
          ),
        );
        final day = DateTime(2027, 2, 1);
        expect(await service.occurrencesBetween(day, day), hasLength(1));
        final nextDay = DateTime(2027, 2, 2);
        expect(await service.occurrencesBetween(nextDay, nextDay), isEmpty);
      },
    );

    test(
      'cache includes events already underway at its lower boundary',
      () async {
        await publish(
          _event(
                uid: 'long',
                summary: 'Project',
                start: '20261201T090000',
                end: '20270201T100000',
              ) +
              _event(
                uid: 'weekly',
                summary: 'Course',
                start: '20261201T090000',
                end: '20270201T100000',
                rrule: 'FREQ=WEEKLY;COUNT=2',
              ),
        );
        expect(
          await starts(),
          unorderedEquals([
            DateTime(2026, 12, 1, 9),
            DateTime(2026, 12, 1, 9),
            DateTime(2026, 12, 8, 9),
          ]),
        );
      },
    );

    test(
      'unresolved or mismatched exception dates preserve the published cache',
      () async {
        final source = await publish(series('FREQ=DAILY;COUNT=2'));
        for (final property in [
          'EXDATE;TZID=Unresolvable/Name:20270131T090000',
          'RECURRENCE-ID;TZID=Unresolvable/Name:20270131T090000',
          'EXDATE;VALUE=DATE:20270131',
        ]) {
          next = CalendarFetchResult(
            statusCode: 200,
            body: _calendar(
              series(
                'FREQ=DAILY;COUNT=2',
              ).replaceFirst('END:VEVENT', '$property\nEND:VEVENT'),
            ),
          );
          await expectLater(
            service.refresh(source.id),
            throwsStateError,
            reason: property,
          );
          expect(
            (await service.sources()).single.cacheRevision,
            source.cacheRevision,
          );
          expect(await starts(), [
            DateTime(2027, 1, 31, 9),
            DateTime(2027, 2, 1, 9),
          ]);
        }
      },
    );

    test('duration applies to every timed and date-only occurrence', () async {
      await publish(
        series(
              'FREQ=DAILY;COUNT=2',
            ).replaceFirst('END:VEVENT', 'DURATION:PT3H\nEND:VEVENT') +
            _event(
              uid: 'week',
              summary: 'Week',
              start: '20270208',
            ).replaceFirst('END:VEVENT', 'DURATION:P1W\nEND:VEVENT'),
      );
      final timed = await service.occurrencesBetween(
        DateTime(2027, 1, 31),
        DateTime(2027, 2, 1),
      );
      expect(timed, hasLength(2));
      for (final row in timed) {
        expect(row.end!.difference(row.start!), const Duration(hours: 3));
      }
      final sunday = DateTime(2027, 2, 14);
      expect(await service.occurrencesBetween(sunday, sunday), hasLength(1));
      final monday = DateTime(2027, 2, 15);
      expect(await service.occurrencesBetween(monday, monday), isEmpty);
    });

    test(
      'invalid civil fields and invalid durations cannot replace a good feed',
      () async {
        final source = await publish(series());
        for (final property in [
          'DTSTART;TZID=Unknown/Zone:20270131T090000\nRRULE:FREQ=DAILY;COUNT=3',
          'DTSTART:20270131T090000\nDTEND;TZID=Unknown/Zone:20270131T100000',
          'DTSTART:20270131T090000\nDTEND:20270131T080000',
          'DTSTART:20270131T090000\nDTEND:20270131T090000',
          'DTSTART:20270231T090000',
          'DTSTART:20270229',
          'DTSTART:20270131T246000Z',
          'DTSTART:20270131T090000\nDTEND:20270231T090000',
          'DTSTART:20270131T090000\nRRULE:FREQ=DAILY;UNTIL=20270231T090000',
          'DTSTART:20270131T090000\nDURATION:PT',
          'DTSTART:20270131T090000\nDURATION:PT2H\nDTEND:20270131T110000',
        ]) {
          next = CalendarFetchResult(
            statusCode: 200,
            body: _calendar(
              series().replaceFirst('DTSTART:20270131T090000', property),
            ),
          );
          await expectLater(
            service.refresh(source.id),
            throwsStateError,
            reason: property,
          );
          expect(
            (await service.sources()).single.cacheRevision,
            source.cacheRevision,
          );
          expect(await starts(), [DateTime(2027, 1, 31, 9)]);
        }
      },
    );
  });
}
