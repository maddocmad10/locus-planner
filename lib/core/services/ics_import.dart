import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import '../utils/recurrence.dart';

/// Recurrence calculations use UTC-shaped fields in the source zone. Only
/// completed slots are converted to instants on the viewing device.
class IcsSeriesClock {
  const IcsSeriesClock(this.zone);
  final tz.Location? zone;
  DateTime civil(DateTime instant) {
    final local = zone == null
        ? instant.toLocal()
        : tz.TZDateTime.from(instant, zone!);
    return DateTime.utc(
      local.year,
      local.month,
      local.day,
      local.hour,
      local.minute,
      local.second,
    );
  }

  DateTime instant(DateTime civil) {
    final location = zone;
    if (location == null) {
      return DateTime(
        civil.year,
        civil.month,
        civil.day,
        civil.hour,
        civil.minute,
        civil.second,
      );
    }
    return DateTime.fromMillisecondsSinceEpoch(
      tz.TZDateTime(
        location,
        civil.year,
        civil.month,
        civil.day,
        civil.hour,
        civil.minute,
        civil.second,
      ).millisecondsSinceEpoch,
    );
  }
}

/// Calendar days are added in the series time zone before elapsed time.
class IcsDuration {
  const IcsDuration(this.days, this.time);
  final int days;
  final Duration time;

  DateTime endAt(DateTime start, IcsSeriesClock clock) {
    final base = days == 0
        ? start
        : clock.instant(clock.civil(start).add(Duration(days: days)));
    return base.add(time);
  }

  static IcsDuration? parse(String raw, {required bool allDay}) {
    final value = raw.trim().toUpperCase();
    final match = RegExp(
      r'^\+?P(?:(\d{1,9})W|(?:(\d{1,9})D)?(?:T(?:(\d{1,9})H)?(?:(\d{1,9})M)?(?:(\d{1,9})S)?)?)$',
    ).firstMatch(value);
    if (match == null ||
        value.endsWith('T') ||
        (allDay && value.contains('T'))) {
      return null;
    }
    int part(int index) => int.parse(match.group(index) ?? '0');
    final days = part(1) * 7 + part(2);
    final seconds = part(3) * 3600 + part(4) * 60 + part(5);
    // Keep arithmetic within the range of four-digit calendar years.
    if (days + seconds ~/ 86400 > 3660000 || (days == 0 && seconds == 0)) {
      return null;
    }
    return IcsDuration(days, Duration(seconds: seconds));
  }
}

/// One VEVENT read from an iCalendar file, before it is written to the
/// database. Times are local [DateTime] values, matching the planner's model.
class IcsEvent {
  const IcsEvent({
    this.uid,
    required this.summary,
    this.description,
    required this.start,
    this.end,
    this.explicitDuration,
    this.category = 'general',
    this.isAllDay = false,
    this.tzid,
    this.tzResolved = true,
    this.clock = const IcsSeriesClock(null),
    this.floatingStart = false,
    this.recurrenceId,
    this.recurrenceIdRaw,
    this.exdates = const [],
    this.rdates = const [],
    this.rawRrule,
    this.recurrenceRule,
    this.recurrenceEnd,
    this.recurrenceCount,
    this.seriesSimplified = false,
    this.reminderMinutes,
    this.cancelled = false,
  });

  final String? uid;
  final String summary;
  final String? description;
  final DateTime start;
  final DateTime? end;
  final IcsDuration? explicitDuration;
  final String category;

  /// Date-only event (`VALUE=DATE`). It imports at local midnight with no
  /// reminder.
  final bool isAllDay;

  /// TZID exactly as written in the file, if any.
  final String? tzid;

  /// False when a TZID could not be resolved and floating local time was used.
  final bool tzResolved;
  final IcsSeriesClock clock;
  final bool floatingStart;

  /// Present on a modified occurrence (RECURRENCE-ID).
  final DateTime? recurrenceId;

  /// RECURRENCE-ID exactly as written, used for a timezone-independent id.
  final String? recurrenceIdRaw;

  /// EXDATE occurrences removed from the series.
  final List<DateTime> exdates;

  /// RDATE occurrences added to the series.
  final List<DateTime> rdates;

  final String? rawRrule;

  /// Mapped rule, or null when the series cannot be represented exactly.
  final String? recurrenceRule;

  /// Last allowed start, generated from UNTIL or COUNT.
  final DateTime? recurrenceEnd;

  /// Feed expansion counts actual dates before EXDATEs and overrides.
  final int? recurrenceCount;

  /// True when any part of the recurrence set cannot be represented.
  final bool seriesSimplified;

  final int? reminderMinutes;

  /// STATUS:CANCELLED on a series or a single modified occurrence.
  final bool cancelled;
}

class IcsParseResult {
  const IcsParseResult({
    required this.events,
    this.skipped = 0,
    this.timezoneFallbacks = 0,
    this.exdatesIgnored = 0,
    this.attachmentsIgnored = 0,
    this.documentComplete = false,
    this.unclosedComponents = const [],
    this.documentErrors = const [],
  });

  final List<IcsEvent> events;

  /// VEVENT blocks without a usable summary or start time.
  final int skipped;

  /// Start/end times whose TZID was not recognized.
  final int timezoneFallbacks;

  /// EXDATE values that could not be parsed.
  final int exdatesIgnored;

  /// ATTACH properties ignored because Locus never imports remote files.
  final int attachmentsIgnored;

  /// True only for exactly one balanced `VCALENDAR` whose nested components all
  /// have matching END lines. Bare VEVENT fragments parsed for file import are
  /// deliberately not complete documents.
  final bool documentComplete;

  /// Components still open at end of input, outermost first.
  final List<String> unclosedComponents;

  /// Structural problems found before end of input, for diagnostics.
  final List<String> documentErrors;

  List<String> get simplifiedSeries => [
    for (final event in events)
      if (event.seriesSimplified) event.summary,
  ];

  /// False when a recurring series had to be flattened to a single event.
  bool get recurrenceFidelityComplete => simplifiedSeries.isEmpty;

  int get simplifiedSeriesCount => simplifiedSeries.length;

  /// A short reason suitable for a feed status message.
  String? get documentProblem {
    if (documentComplete) return null;
    if (documentErrors.isNotEmpty) return documentErrors.first;
    if (unclosedComponents.isNotEmpty) {
      return 'Missing END for ${unclosedComponents.join(', ')}.';
    }
    return 'The calendar document is incomplete.';
  }
}

/// Thrown by [IcsParser.parseDocument] when the byte stream is not one complete
/// iCalendar document. Truncated feeds must not replace a good cache.
class IcsIncompleteDocumentException extends FormatException {
  const IcsIncompleteDocumentException(
    super.message, {
    this.unclosedComponents = const [],
  });

  final List<String> unclosedComponents;
}

/// Minimal RFC 5545 reader for the event fields Locus understands.
///
/// Unsupported recurrence rules are imported as single events rather than
/// guessed, and the caller is told which ones were simplified. UNTIL and COUNT
/// are converted to the event's [IcsEvent.recurrenceEnd], TZID is resolved with
/// the IANA database, and EXDATE/RECURRENCE-ID are preserved.
class IcsParser {
  static bool _timeZonesReady = false;

  static void _ensureTimeZones() {
    if (_timeZonesReady) return;
    tzdata.initializeTimeZones();
    _timeZonesReady = true;
  }

  /// Lenient reader used by file import. Bare VEVENT fragments are accepted so
  /// users can still import hand-trimmed snippets; use [parseDocument] when the
  /// caller needs one complete iCalendar envelope.
  static IcsParseResult parse(String source) => _parse(source);

  /// Strict reader for network feeds. Returns the parsed events only when the
  /// input is exactly one balanced `VCALENDAR` document.
  static IcsParseResult parseDocument(String source) {
    final result = _parse(source, strictDates: true);
    if (!result.documentComplete) {
      throw IcsIncompleteDocumentException(
        result.documentProblem ?? 'The calendar document is incomplete.',
        unclosedComponents: result.unclosedComponents,
      );
    }
    return result;
  }

  static IcsParseResult _parse(String source, {bool strictDates = false}) {
    _ensureTimeZones();
    final lines = _unfold(source);
    final events = <IcsEvent>[];
    var skipped = 0;
    var timezoneFallbacks = 0;
    var exdatesIgnored = 0;
    var attachmentsIgnored = 0;
    var inEvent = false;
    var inAlarm = false;
    Map<String, List<_IcsProperty>>? current;
    final document = _DocumentScan();

    for (final line in lines) {
      final upper = line.toUpperCase();
      final directive = _componentDirective(upper);
      if (strictDates &&
          _boundaryPrefix.hasMatch(upper) &&
          !_validBoundary.hasMatch(upper)) {
        throw const FormatException('Malformed calendar component boundary.');
      }
      if (directive != null) {
        if (strictDates &&
            upper !=
                '${directive.isBegin ? 'BEGIN' : 'END'}:${directive.name}') {
          throw const FormatException('Malformed calendar component boundary.');
        }
        if (directive.isBegin) {
          if (strictDates &&
              directive.name == 'VEVENT' &&
              (document.open.length != 1 ||
                  document.open.single != 'VCALENDAR')) {
            throw const FormatException(
              'VEVENT must be a direct child of VCALENDAR.',
            );
          }
          document.begin(directive.name);
        } else {
          document.end(directive.name);
        }
      }
      if (upper == 'BEGIN:VEVENT') {
        inEvent = true;
        inAlarm = false;
        current = <String, List<_IcsProperty>>{};
        continue;
      }
      if (upper == 'END:VEVENT') {
        if (inEvent && current != null) {
          final parsed = _toEvent(current, strictDates: strictDates);
          if (parsed == null) {
            skipped++;
          } else {
            events.add(parsed.event);
            timezoneFallbacks += parsed.timezoneFallbacks;
            exdatesIgnored += parsed.exdatesIgnored;
            attachmentsIgnored += parsed.attachmentsIgnored;
          }
        }
        inEvent = false;
        inAlarm = false;
        current = null;
        continue;
      }
      if (!inEvent || current == null) continue;

      if (upper == 'BEGIN:VALARM') {
        inAlarm = true;
        continue;
      }
      if (upper == 'END:VALARM') {
        inAlarm = false;
        continue;
      }

      final property = _parseProperty(line);
      if (property == null) continue;
      if (inAlarm && property.name != 'TRIGGER') continue;
      if (strictDates &&
          _singleEventProperties.contains(property.name) &&
          current.containsKey(property.name)) {
        throw FormatException('Repeated VEVENT property ${property.name}.');
      }
      current.putIfAbsent(property.name, () => []).add(property);
    }

    return IcsParseResult(
      events: events,
      skipped: skipped,
      timezoneFallbacks: timezoneFallbacks,
      exdatesIgnored: exdatesIgnored,
      attachmentsIgnored: attachmentsIgnored,
      documentComplete: document.complete,
      unclosedComponents: List.unmodifiable(document.open),
      documentErrors: List.unmodifiable(document.errors),
    );
  }

  static final _boundaryPrefix = RegExp(r'^(BEGIN|END)(?:[^A-Z0-9-]|$)');
  static final _validBoundary = RegExp(r'^(BEGIN|END):[A-Z0-9-]+$');
  static const _singleEventProperties = {
    'UID',
    'DTSTAMP',
    'DTSTART',
    'DTEND',
    'DURATION',
    'RECURRENCE-ID',
    'CLASS',
    'CREATED',
    'DESCRIPTION',
    'GEO',
    'LAST-MODIFIED',
    'LOCATION',
    'ORGANIZER',
    'PRIORITY',
    'SEQUENCE',
    'STATUS',
    'SUMMARY',
    'TRANSP',
    'URL',
  };

  static ({bool isBegin, String name})? _componentDirective(String upper) {
    if (upper.startsWith('BEGIN:')) {
      final name = upper.substring(6).trim();
      return name.isEmpty ? null : (isBegin: true, name: name);
    }
    if (upper.startsWith('END:')) {
      final name = upper.substring(4).trim();
      return name.isEmpty ? null : (isBegin: false, name: name);
    }
    return null;
  }

  static ({
    IcsEvent event,
    int timezoneFallbacks,
    int exdatesIgnored,
    int attachmentsIgnored,
  })?
  _toEvent(
    Map<String, List<_IcsProperty>> values, {
    required bool strictDates,
  }) {
    final startProperty = _first(values, 'DTSTART');
    if (startProperty == null) return null;
    final start = _parseDate(startProperty);
    if (start == null) return null;

    final summary = _first(values, 'SUMMARY');
    final title = summary == null ? '' : _unescapeIcsText(summary.value).trim();
    if (title.isEmpty) return null;

    var timezoneFallbacks = 0;
    if (!start.tzResolved) timezoneFallbacks++;

    final endProperty = _first(values, 'DTEND');
    DateTime? end;
    if (endProperty != null) {
      final parsedEnd = _parseDate(endProperty);
      if (parsedEnd == null || parsedEnd.isAllDay != start.isAllDay) {
        return null;
      }
      if (!parsedEnd.tzResolved) timezoneFallbacks++;
      if (parsedEnd.value.isAfter(start.value)) {
        end = parsedEnd.value;
      } else if (strictDates) {
        return null;
      }
    }

    final description = _first(values, 'DESCRIPTION');
    final category = _category(_first(values, 'CATEGORIES')?.value);
    final reminder = start.isAllDay
        ? null
        : _parseTrigger(_first(values, 'TRIGGER')?.value);
    final uid = _first(values, 'UID')?.value.trim();
    final tzid = startProperty.parameters['TZID'];
    final recurrenceIdProperty = _first(values, 'RECURRENCE-ID');
    if (strictDates &&
        recurrenceIdProperty != null &&
        (uid == null || uid.isEmpty)) {
      throw const FormatException('A recurrence override requires a UID.');
    }
    final parsedId = recurrenceIdProperty == null
        ? null
        : _parseDate(recurrenceIdProperty);
    final recurrenceId = parsedId?.value;

    final exdates = <DateTime>[];
    var exdatesIgnored = 0;
    for (final property in values['EXDATE'] ?? const <_IcsProperty>[]) {
      for (final raw in property.value.split(',')) {
        final parsed = _parseDate(
          _IcsProperty(
            name: property.name,
            parameters: property.parameters,
            value: raw,
          ),
        );
        if (parsed == null ||
            !parsed.tzResolved ||
            parsed.isAllDay != start.isAllDay) {
          exdatesIgnored++;
        } else {
          exdates.add(parsed.value);
        }
      }
    }

    var incompleteSet =
        exdatesIgnored > 0 ||
        (values['RRULE']?.length ?? 0) > 1 ||
        (recurrenceIdProperty != null &&
            (parsedId == null ||
                !parsedId.tzResolved ||
                parsedId.isAllDay != start.isAllDay ||
                recurrenceIdProperty.parameters.containsKey('RANGE')));
    final rdates = <DateTime>[];
    for (final property in values['RDATE'] ?? const <_IcsProperty>[]) {
      for (final raw in property.value.split(',')) {
        final parsed = _parseDate(
          _IcsProperty(
            name: property.name,
            parameters: property.parameters,
            value: raw,
          ),
        );
        if (parsed == null ||
            parsed.isAllDay != start.isAllDay ||
            !parsed.tzResolved) {
          incompleteSet = true;
        } else {
          rdates.add(parsed.value);
        }
      }
    }

    final clock = IcsSeriesClock(
      start.isAllDay
          ? null
          : startProperty.value.toUpperCase().endsWith('Z')
          ? tz.UTC
          : tzid == null
          ? null
          : _locationFor(tzid),
    );
    final durationProperty = _first(values, 'DURATION');
    IcsDuration? duration;
    if (durationProperty != null) {
      if (endProperty != null || values['DURATION']!.length != 1) return null;
      duration = IcsDuration.parse(
        durationProperty.value,
        allDay: start.isAllDay,
      );
      if (duration == null) return null;
      end = duration.endAt(start.value, clock);
      if (end.year > 9999) return null;
    }
    final rrule = _parseRule(
      _first(values, 'RRULE')?.value,
      clock.civil(start.value),
      clock,
    );

    return (
      event: IcsEvent(
        uid: uid == null || uid.isEmpty ? null : uid,
        summary: title,
        description: description == null
            ? null
            : _unescapeIcsText(description.value),
        start: start.value,
        end: end,
        explicitDuration: duration,
        category: category,
        isAllDay: start.isAllDay,
        tzid: tzid,
        clock: clock,
        floatingStart:
            !start.isAllDay &&
            (tzid == null || tzid.isEmpty) &&
            !startProperty.value.toUpperCase().endsWith('Z'),
        tzResolved: start.tzResolved,
        recurrenceId: recurrenceId,
        recurrenceIdRaw: recurrenceIdProperty?.value.trim(),
        exdates: exdates,
        rdates: rdates,
        rawRrule: _first(values, 'RRULE')?.value,
        recurrenceRule: rrule.rule,
        recurrenceEnd: rrule.end,
        recurrenceCount: rrule.count,
        seriesSimplified: rrule.simplified || incompleteSet,
        reminderMinutes: reminder,
        cancelled:
            (_first(values, 'STATUS')?.value.trim().toUpperCase() ?? '') ==
            'CANCELLED',
      ),
      timezoneFallbacks: timezoneFallbacks,
      exdatesIgnored: exdatesIgnored,
      // Locus never fetches ATTACH URIs. Counting them makes the import
      // report honest without opening a network connection.
      attachmentsIgnored: (values['ATTACH'] ?? const []).length,
    );
  }

  static List<String> _unfold(String source) {
    final text = source.startsWith('\uFEFF') ? source.substring(1) : source;
    final physical = text
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .split('\n');
    final lines = <String>[];
    for (final line in physical) {
      if (line.isEmpty) continue;
      if ((line.startsWith(' ') || line.startsWith('\t')) && lines.isNotEmpty) {
        lines[lines.length - 1] += line.substring(1);
      } else {
        lines.add(line);
      }
    }
    return lines;
  }

  /// Splits a content line into name, parameters and value. Quoted parameter
  /// values may contain `;`, `:` and `,`; the value starts after the first
  /// colon outside quotes.
  static _IcsProperty? _parseProperty(String line) {
    var quoted = false;
    var colon = -1;
    for (var i = 0; i < line.length; i++) {
      final char = line[i];
      if (char == '"') quoted = !quoted;
      if (!quoted && char == ':') {
        colon = i;
        break;
      }
    }
    if (colon <= 0) return null;

    final header = line.substring(0, colon);
    final value = line.substring(colon + 1);
    final parts = _splitOutsideQuotes(header, ';');
    if (parts.isEmpty || parts.first.isEmpty) return null;
    final name = parts.first.toUpperCase();
    final parameters = <String, String>{};
    for (final part in parts.skip(1)) {
      final equals = part.indexOf('=');
      if (equals <= 0) continue;
      final key = part.substring(0, equals).toUpperCase();
      final rawValue = part.substring(equals + 1);
      parameters[key] = rawValue.startsWith('"') && rawValue.endsWith('"')
          ? rawValue.substring(1, rawValue.length - 1)
          : rawValue;
    }
    return _IcsProperty(name: name, parameters: parameters, value: value);
  }

  static List<String> _splitOutsideQuotes(String input, String separator) {
    final parts = <String>[];
    final buffer = StringBuffer();
    var quoted = false;
    for (var i = 0; i < input.length; i++) {
      final char = input[i];
      if (char == '"') quoted = !quoted;
      if (!quoted && char == separator) {
        parts.add(buffer.toString());
        buffer.clear();
      } else {
        buffer.write(char);
      }
    }
    parts.add(buffer.toString());
    return parts;
  }

  static _IcsProperty? _first(
    Map<String, List<_IcsProperty>> values,
    String name,
  ) {
    final list = values[name];
    if (list == null || list.isEmpty) return null;
    return list.first;
  }

  // Dart normalizes out-of-range fields instead of rejecting them. Validate
  // the original civil fields before applying a zone or publishing a feed.
  static bool _validCalendarFields(String value) {
    final fields = RegExp(
      r'^(\d{4})-?(\d{2})-?(\d{2})(?:[Tt ](\d{2}):?(\d{2})(?::?(\d{2}))?)?',
    ).firstMatch(value);
    if (fields == null) return false;
    int part(int index) => int.parse(fields.group(index) ?? '0');
    final year = part(1), month = part(2), day = part(3);
    return year > 0 &&
        month >= 1 &&
        month <= 12 &&
        day >= 1 &&
        day <= DateTime.utc(year, month + 1, 0).day &&
        part(4) < 24 &&
        part(5) < 60 &&
        part(6) < 60;
  }

  static ({DateTime value, bool tzResolved, bool isAllDay})? _parseDate(
    _IcsProperty property,
  ) {
    final value = property.value.trim();
    if (!_validCalendarFields(value)) return null;
    final dateOnly = RegExp(r'^(\d{4})(\d{2})(\d{2})$').firstMatch(value);
    if (dateOnly != null) {
      return (
        value: DateTime(
          int.parse(dateOnly.group(1)!),
          int.parse(dateOnly.group(2)!),
          int.parse(dateOnly.group(3)!),
        ),
        tzResolved: true,
        isAllDay: true,
      );
    }

    final utc = RegExp(
      r'^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z$',
    ).firstMatch(value);
    if (utc != null) {
      return (
        value: DateTime.utc(
          int.parse(utc.group(1)!),
          int.parse(utc.group(2)!),
          int.parse(utc.group(3)!),
          int.parse(utc.group(4)!),
          int.parse(utc.group(5)!),
          int.parse(utc.group(6)!),
        ).toLocal(),
        tzResolved: true,
        isAllDay: false,
      );
    }

    final local = RegExp(
      r'^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})?$',
    ).firstMatch(value);
    if (local != null) {
      final year = int.parse(local.group(1)!);
      final month = int.parse(local.group(2)!);
      final day = int.parse(local.group(3)!);
      final hour = int.parse(local.group(4)!);
      final minute = int.parse(local.group(5)!);
      final second = int.tryParse(local.group(6) ?? '') ?? 0;
      final tzid = property.parameters['TZID'];
      if (tzid != null && tzid.isNotEmpty) {
        final location = _locationFor(tzid);
        if (location != null) {
          return (
            value: tz.TZDateTime(
              location,
              year,
              month,
              day,
              hour,
              minute,
              second,
            ).toLocal(),
            tzResolved: true,
            isAllDay: false,
          );
        }
        return (
          value: DateTime(year, month, day, hour, minute, second),
          tzResolved: false,
          isAllDay: false,
        );
      }
      return (
        value: DateTime(year, month, day, hour, minute, second),
        tzResolved: true,
        isAllDay: false,
      );
    }

    final parsed = DateTime.tryParse(value);
    if (parsed == null) return null;
    return (
      value: parsed.toLocal(),
      tzResolved: true,
      isAllDay: value.length == 8,
    );
  }

  static tz.Location? _locationFor(String tzid) {
    final iana = _windowsZones[tzid.toLowerCase()] ?? tzid;
    try {
      return tz.getLocation(iana);
    } catch (_) {
      return null;
    }
  }

  static const _windowsZones = <String, String>{
    'utc': 'UTC',
    'gmt standard time': 'Europe/London',
    'eastern standard time': 'America/New_York',
    'central standard time': 'America/Chicago',
    'mountain standard time': 'America/Denver',
    'pacific standard time': 'America/Los_Angeles',
    'romance standard time': 'Europe/Paris',
    'w. europe standard time': 'Europe/Berlin',
    'central europe standard time': 'Europe/Budapest',
    'india standard time': 'Asia/Kolkata',
    'china standard time': 'Asia/Shanghai',
    'tokyo standard time': 'Asia/Tokyo',
    'aus eastern standard time': 'Australia/Sydney',
  };

  static String _category(String? raw) {
    if (raw == null) return 'general';
    final first = _unescapeIcsText(raw).split(',').first.trim();
    return first.isEmpty ? 'general' : first.toLowerCase();
  }

  static int? _parseTrigger(String? raw) {
    if (raw == null) return null;
    final value = raw.trim().toUpperCase();
    final match = RegExp(
      r'^-P(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:(\d+)S)?)?$',
    ).firstMatch(value);
    if (match == null) return null;

    final days = int.tryParse(match.group(1) ?? '') ?? 0;
    final hours = int.tryParse(match.group(2) ?? '') ?? 0;
    final minutes = int.tryParse(match.group(3) ?? '') ?? 0;
    final seconds = int.tryParse(match.group(4) ?? '') ?? 0;
    final totalSeconds = ((days * 24 + hours) * 60 + minutes) * 60 + seconds;
    if (totalSeconds <= 0) return null;
    return (totalSeconds / 60).ceil();
  }

  static ({String? rule, DateTime? end, int? count, bool simplified})
  _parseRule(String? raw, DateTime start, IcsSeriesClock clock) {
    if (raw == null) {
      return (rule: null, end: null, count: null, simplified: false);
    }
    const unsupported = (rule: null, end: null, count: null, simplified: true);
    final parts = <String, String>{};
    for (final part in raw.split(';')) {
      final pair = part.split('=');
      if (pair.length != 2 || pair.last.isEmpty) return unsupported;
      final key = pair.first.toUpperCase();
      if (parts.containsKey(key)) return unsupported;
      parts[key] = pair.last.toUpperCase();
    }
    // An unhandled selector changes the dates. A subscription must retain
    // the last complete generation instead of publishing a broader series.
    final frequency = parts['FREQ'];
    final allowed = {
      'FREQ',
      'INTERVAL',
      'UNTIL',
      'COUNT',
      'WKST',
      if (frequency == 'WEEKLY') 'BYDAY',
      if (frequency == 'MONTHLY') 'BYMONTHDAY',
    };
    if (!allowed.containsAll(parts.keys) ||
        (parts.containsKey('WKST') &&
            !const {
              'MO',
              'TU',
              'WE',
              'TH',
              'FR',
              'SA',
              'SU',
            }.contains(parts['WKST'])) ||
        (parts.containsKey('BYMONTHDAY') &&
            int.tryParse(parts['BYMONTHDAY']!) != start.day)) {
      return unsupported;
    }
    final interval = int.tryParse(parts['INTERVAL'] ?? '1');
    final count = int.tryParse(parts['COUNT'] ?? '');
    if (parts.containsKey('COUNT') &&
        (parts.containsKey('UNTIL') || count == null || count < 1)) {
      return unsupported;
    }
    String? rule;
    switch (parts['FREQ']) {
      case 'DAILY':
        if (interval == 1) rule = Recurrence.daily;
      case 'WEEKLY':
        final byDay = parts['BYDAY'];
        if (byDay == null) {
          if (interval == 1) rule = Recurrence.weekly;
          if (interval == 2) rule = Recurrence.biweekly;
        } else {
          final days = byDay
              .split(',')
              .map((day) => day.trim())
              .where((day) => day.isNotEmpty)
              .toSet();
          if (interval == 1 &&
              days.length == 5 &&
              days.containsAll(const ['MO', 'TU', 'WE', 'TH', 'FR'])) {
            rule = Recurrence.weekdays;
          } else if (days.length == 1 &&
              days.first == _weekdayCode(start.weekday)) {
            if (interval == 1) rule = Recurrence.weekly;
            if (interval == 2) rule = Recurrence.biweekly;
          }
        }
      case 'MONTHLY':
        if (interval == 1) rule = Recurrence.monthly;
      case 'YEARLY':
        if (interval == 1) rule = Recurrence.yearly;
    }
    if (rule == null) return unsupported;
    DateTime? end;
    final until = parts['UNTIL'];
    if (until != null) {
      end = _parseUntil(until);
      if (end == null) return unsupported;
      if (!until.endsWith('Z')) {
        end = clock.instant(end);
      }
    }
    if (count != null) {
      final slot = Recurrence.occurrenceAt(start, rule, count - 1);
      final last = slot == null ? null : clock.instant(slot);
      if (last != null && (end == null || last.isBefore(end))) end = last;
    }
    return (rule: rule, end: end, count: count, simplified: false);
  }

  static DateTime? _parseUntil(String raw) {
    final value = raw.trim();
    if (!_validCalendarFields(value)) return null;
    final dateOnly = RegExp(r'^(\d{4})(\d{2})(\d{2})$').firstMatch(value);
    if (dateOnly != null) {
      return DateTime(
        int.parse(dateOnly.group(1)!),
        int.parse(dateOnly.group(2)!),
        int.parse(dateOnly.group(3)!),
        23,
        59,
        59,
      );
    }
    final utc = RegExp(
      r'^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z$',
    ).firstMatch(value);
    if (utc != null) {
      return DateTime.utc(
        int.parse(utc.group(1)!),
        int.parse(utc.group(2)!),
        int.parse(utc.group(3)!),
        int.parse(utc.group(4)!),
        int.parse(utc.group(5)!),
        int.parse(utc.group(6)!),
      ).toLocal();
    }
    final local = RegExp(
      r'^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})?$',
    ).firstMatch(value);
    if (local != null) {
      return DateTime(
        int.parse(local.group(1)!),
        int.parse(local.group(2)!),
        int.parse(local.group(3)!),
        int.parse(local.group(4)!),
        int.parse(local.group(5)!),
        int.tryParse(local.group(6) ?? '') ?? 0,
      );
    }
    return DateTime.tryParse(value)?.toLocal();
  }

  static String _weekdayCode(int weekday) => switch (weekday) {
    DateTime.monday => 'MO',
    DateTime.tuesday => 'TU',
    DateTime.wednesday => 'WE',
    DateTime.thursday => 'TH',
    DateTime.friday => 'FR',
    DateTime.saturday => 'SA',
    _ => 'SU',
  };

  static String _unescapeIcsText(String value) {
    final out = StringBuffer();
    for (var i = 0; i < value.length; i++) {
      final char = value[i];
      if (char != '\\' || i + 1 >= value.length) {
        out.write(char);
        continue;
      }
      final next = value[++i];
      switch (next) {
        case 'n':
        case 'N':
          out.write('\n');
          break;
        case ',':
          out.write(',');
          break;
        case ';':
          out.write(';');
          break;
        case '\\':
          out.write('\\');
          break;
        default:
          out.write(next);
      }
    }
    return out.toString();
  }
}

/// Tracks the BEGIN/END nesting of one iCalendar byte stream.
class _DocumentScan {
  final List<String> open = [];
  final List<String> errors = [];
  var _calendarsOpened = 0;
  var _calendarsClosed = 0;
  var _outsideCalendar = 0;

  void begin(String name) {
    if (name == 'VCALENDAR') {
      _calendarsOpened++;
    } else if (!open.contains('VCALENDAR')) {
      _outsideCalendar++;
      _addError('BEGIN:$name appears outside VCALENDAR');
    }
    open.add(name);
  }

  void end(String name) {
    if (name == 'VCALENDAR') _calendarsClosed++;
    if (open.isEmpty) {
      _addError('END:$name has no matching BEGIN');
      return;
    }
    final expected = open.removeLast();
    if (expected != name) {
      _addError('END:$name does not match BEGIN:$expected');
    }
  }

  void _addError(String message) {
    if (errors.length < 20) errors.add(message);
  }

  bool get complete =>
      _calendarsOpened == 1 &&
      _calendarsClosed == 1 &&
      open.isEmpty &&
      _outsideCalendar == 0 &&
      errors.isEmpty;
}

class _IcsProperty {
  const _IcsProperty({
    required this.name,
    required this.parameters,
    required this.value,
  });

  final String name;
  final Map<String, String> parameters;
  final String value;
}
