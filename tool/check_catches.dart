import 'dart:convert';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';
import 'package:path/path.dart' as p;

class _CatchAudit extends RecursiveAstVisitor<void> {
  _CatchAudit(this.source, this.path, this.checkReasons);

  final String source;
  final String path;
  final bool checkReasons;
  int count = 0;
  bool missingReason = false;

  @override
  void visitCatchClause(CatchClause node) {
    final type = node.exceptionType?.toSource();
    if (type == null ||
        (type == 'Object' && node.exceptionParameter?.name.lexeme == '_')) {
      count++;
      if (checkReasons && node.exceptionParameter?.name.lexeme == '_') {
        final firstLine = source
            .substring(node.body.leftBracket.end, node.body.rightBracket.offset)
            .trimLeft()
            .split('\n')
            .first;
        if (!firstLine.startsWith('// ') || firstLine.length < 8) {
          final line =
              '\n'.allMatches(source.substring(0, node.offset)).length + 1;
          stderr.writeln(
            '$path:$line explain why this catch discards the exception',
          );
          missingReason = true;
        }
      }
    }
    super.visitCatchClause(node);
  }
}

Future<void> main(List<String> arguments) async {
  final checkedPaths = <String>{};
  final counts = <String, int>{};
  var failed = false;
  for (final file in [
    for (final root in ['lib', 'test', 'integration_test', 'tool'])
      if (Directory(root).existsSync())
        ...Directory(root).listSync(recursive: true).whereType<File>(),
  ]) {
    if (!file.path.endsWith('.dart') || file.path.endsWith('.g.dart')) continue;
    final path = p.split(file.path).join('/');
    final text = file.readAsStringSync();
    if (!RegExp(r'\bcatch\s*\(').hasMatch(text)) continue;
    final audit = _CatchAudit(
      text,
      path,
      path.startsWith('lib/core/db/') ||
          path.startsWith('lib/core/security/') ||
          path == 'lib/core/services/lan_sync_server.dart' ||
          path == 'lib/core/services/sync_change_applier.dart',
    );
    parseString(content: text, path: path).unit.accept(audit);
    failed |= audit.missingReason;
    if (audit.count != 0) {
      checkedPaths.add(p.normalize(p.absolute(file.path)));
      counts.update(
        p.posix.dirname(path),
        (previous) => previous + audit.count,
        ifAbsent: () => audit.count,
      );
    }
  }
  final baseline = File('tool/catch_baseline.json');
  if (arguments.length == 1 && arguments.single == '--print-counts') {
    final dirs = counts.keys.toList()..sort();
    stdout.writeln(
      const JsonEncoder.withIndent(
        '  ',
      ).convert({for (final dir in dirs) dir: counts[dir]}),
    );
  } else {
    final allowed =
        jsonDecode(baseline.readAsStringSync()) as Map<String, dynamic>;
    for (final entry in counts.entries) {
      final limit = (allowed[entry.key] as int?) ?? 0;
      if (entry.value > limit) {
        stderr.writeln(
          '${entry.key} has ${entry.value} broad catches. Baseline is $limit.',
        );
        failed = true;
      }
    }
  }
  if (failed) {
    exitCode = 1;
  } else if (arguments.contains('--analyze')) {
    await _analyze(checkedPaths);
  }
}

/// Keep the global warning visible in the IDE. In CI, the audited catch
/// counts enforce the existing baseline and every other diagnostic is fatal.
Future<void> _analyze(Set<String> checkedPaths) async {
  final result = await Process.run(Platform.resolvedExecutable, [
    'analyze',
    '--format=machine',
    '--fatal-infos',
  ]);
  var existingWarnings = 0;
  var unexpectedOutput = false;
  for (final line in const LineSplitter().convert(
    '${result.stdout}\n${result.stderr}',
  )) {
    if (line.trim().isEmpty) continue;
    final fields = line.split('|');
    if (fields.length >= 8 &&
        fields[0] == 'WARNING' &&
        fields[2] == 'AVOID_CATCHES_WITHOUT_ON_CLAUSES' &&
        checkedPaths.contains(p.normalize(p.absolute(fields[3])))) {
      existingWarnings++;
    } else {
      stderr.writeln(line);
      unexpectedOutput = true;
    }
  }
  if (unexpectedOutput || (result.exitCode != 0 && existingWarnings == 0)) {
    exitCode = 1;
    return;
  }
  stdout.writeln(
    'Strict analysis passed with $existingWarnings catch warnings covered by the baseline.',
  );
}
