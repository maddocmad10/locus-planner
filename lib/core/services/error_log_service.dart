import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../utils/app_clock.dart';

class ErrorLogService {
  const ErrorLogService._();

  // The complete line grammar is shared with diagnostics. Drop every line
  // from older logs that might contain arbitrary exception or stack text.
  static final safeLine = RegExp(
    r'^locus-v2 [0-9T:Z.-]{20,32} (file|network|format|state|argument|other) frames=[0-9]+$',
  );

  static String safeEntry(Object error, StackTrace stack) {
    final category = switch (error) {
      FileSystemException() => 'file',
      SocketException() => 'network',
      FormatException() => 'format',
      StateError() => 'state',
      ArgumentError() => 'argument',
      _ => 'other',
    };
    final frames = const LineSplitter().convert(stack.toString()).length;
    return 'locus-v2 ${AppClock.now().toUtc().toIso8601String()} $category frames=$frames';
  }

  static Future<void> log(Object error, StackTrace stack) async {
    try {
      final support = await getApplicationSupportDirectory();
      final logFile = File(
        '${support.path}${Platform.pathSeparator}locus_error.log',
      );
      await logFile.parent.create(recursive: true);
      final entry = utf8.encode('${safeEntry(error, stack)}\n');
      const maxLogBytes = 1024 * 1024;
      final existingBytes = await logFile.exists() ? await logFile.length() : 0;
      if (existingBytes + entry.length <= maxLogBytes) {
        await logFile.writeAsBytes(entry, mode: FileMode.append, flush: true);
        return;
      }

      for (var generation = 2; generation >= 1; generation--) {
        final source = File('${logFile.path}.$generation');
        if (!await source.exists()) continue;
        final target = File('${logFile.path}.${generation + 1}');
        if (await target.exists()) await target.delete();
        await source.rename(target.path);
      }
      if (await logFile.exists()) {
        await logFile.rename('${logFile.path}.1');
      }
      await logFile.writeAsBytes(entry, flush: true);
    } catch (_) {
      // Error reporting must never become another failure.
    }
  }
}
