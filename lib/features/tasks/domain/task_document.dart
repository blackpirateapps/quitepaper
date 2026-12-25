import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';
import '../../../core/markdown/markdown_checklist_helper.dart';
import '../../editor/domain/rich_document.dart';
import '../../editor/domain/task_metadata.dart';
import 'package:markdown/markdown.dart' as md;

export '../../editor/domain/task_metadata.dart';

class TaskOccurrence {
  const TaskOccurrence({
    required this.ordinal,
    required this.start,
    required this.end,
    required this.checkOffset,
    required this.text,
    required this.completed,
    this.heading,
    this.metadata,
    this.blockId,
  });
  final int ordinal;
  final int start;
  final int end;
  final int checkOffset;
  final String text;
  final bool completed;
  final String? heading;
  final TaskMetadata? metadata;
  String? get description => metadata?.description;
  final String? blockId;
}

class StaleTask implements Exception {
  const StaleTask([
    this.message = 'This task changed. Refresh Tasks and try again.',
  ]);
  final String message;
  @override
  String toString() => message;
}

/// Format-preserving task commands. Reads never write canonical content.
abstract final class TaskDocument {
  static String version(String content) =>
      sha256.convert(utf8.encode(content)).toString();

  static List<TaskOccurrence> extract(String content) {
    if (RichDocument.isJson(content)) {
      final data = jsonDecode(content) as Map<String, dynamic>;
      final blocks = data['blocks'] as List;
      final result = <TaskOccurrence>[];
      String? heading;
      for (var i = 0; i < blocks.length; i++) {
        final b = blocks[i] as Map<String, dynamic>;
        final text = (b['spans'] as List? ?? [])
            .map((s) => (s as Map)['text'] ?? '')
            .join();
        if (b['type'] == 'heading') heading = text;
        if (b['type'] != 'checklist_item') continue;
        result.add(
          TaskOccurrence(
            ordinal: result.length,
            start: i,
            end: i + 1,
            checkOffset: 0,
            text: text,
            completed: b['isChecked'] == true,
            heading: heading,
            metadata: TaskMetadata.fromJson(b['task']),
            blockId: b['id'] as String?,
          ),
        );
      }
      return result;
    }
    return MarkdownChecklistHelper.occurrences(content).map((item) {
      final parsed = TaskMetadata.parseTerminal(
        content.substring(item.start, item.end),
      );
      final title = parsed.text
          .substring(item.checkOffset + 2 - item.start)
          .trimLeft();
      return TaskOccurrence(
        ordinal: item.ordinal,
        start: item.start,
        end: item.end,
        checkOffset: item.checkOffset,
        text: md.Document(extensionSet: md.ExtensionSet.gitHubWeb)
            .parseInline([title, ...item.continuation].join('\n'))
            .map((n) => n.textContent)
            .join(),
        completed: item.completed,
        heading: item.heading,
        metadata: parsed.metadata,
      );
    }).toList();
  }

  static TaskOccurrence resolve(
    String content, {
    required String expectedVersion,
    required int ordinal,
    String? taskId,
  }) {
    final tasks = extract(content);
    if (taskId != null) {
      final found = tasks.where((t) => t.metadata?.id == taskId).toList();
      if (found.length != 1) throw const StaleTask();
      return found.single;
    }
    if (version(content) != expectedVersion ||
        ordinal < 0 ||
        ordinal >= tasks.length) {
      throw const StaleTask();
    }
    final found = tasks[ordinal];
    if (found.metadata != null &&
        tasks.where((t) => t.metadata?.id == found.metadata!.id).length != 1) {
      throw const StaleTask(
        'Task identity is duplicated. Edit the source to repair it before changing its date.',
      );
    }
    return found;
  }

  static String setCompleted(String content, TaskOccurrence task, bool value) {
    if (RichDocument.isJson(content)) {
      final data = jsonDecode(content) as Map<String, dynamic>;
      (data['blocks'] as List)[task.start]['isChecked'] = value;
      return jsonEncode(data);
    }
    return content.replaceRange(
      task.checkOffset,
      task.checkOffset + 1,
      value ? 'x' : ' ',
    );
  }

  static String setDate(
    String content,
    TaskOccurrence task,
    TaskDate? date, {
    String? newId,
  }) {
    final metadata =
        task.metadata ?? TaskMetadata(id: newId ?? const Uuid().v4());
    return _setMetadata(content, task, metadata.withDate(date));
  }

  static String setDescription(
    String content,
    TaskOccurrence task,
    String? description,
  ) {
    final value = TaskMetadata.normalizeDescription(description);
    if (value == task.description) return content;
    final metadata = task.metadata ?? TaskMetadata(id: const Uuid().v4());
    return _setMetadata(content, task, metadata.withDescription(value));
  }

  static String _setMetadata(
    String content,
    TaskOccurrence task,
    TaskMetadata metadata,
  ) {
    if (RichDocument.isJson(content)) {
      final data = jsonDecode(content) as Map<String, dynamic>;
      final block = (data['blocks'] as List)[task.start] as Map;
      if (block['task'] != null &&
          TaskMetadata.fromJson(block['task']) == null) {
        throw const StaleTask(
          'Unsupported task metadata. Edit in Source mode to repair it.',
        );
      }
      block['task'] = metadata.toJson();
      return jsonEncode(data);
    }
    final line = content.substring(task.start, task.end);
    final parsed = TaskMetadata.parseTerminal(line);
    if (parsed.metadata == null && line.contains('qp-task:')) {
      throw const StaleTask(
        'Unrecognized task metadata. Repair it in Source mode before editing task details.',
      );
    }
    final updated = '${parsed.text}${metadata.comment}';
    if (TaskMetadata.parseTerminal(updated).metadata == null) {
      throw const StaleTask(
        'Repair the task line’s Markdown before editing its details.',
      );
    }
    return content.replaceRange(task.start, task.end, updated);
  }

  static String _literal(String text) => text.replaceAllMapped(
    RegExp(r'[\\`*_{}\[\]()<>#+.!|~$=-]'),
    (m) => '\\${m[0]}',
  );

  static String rename(String content, TaskOccurrence task, String text) {
    if (text.trim().isEmpty || text.contains(RegExp(r'[\r\n\u2028\u2029]'))) {
      throw const StaleTask('Enter a task name on a single line.');
    }
    if (text.trim() == task.text.split('\n').first) return content;
    if (RichDocument.isJson(content)) {
      final data = jsonDecode(content) as Map<String, dynamic>;
      (data['blocks'] as List)[task.start]['spans'] = [
        {'text': text.trim()},
      ];
      return jsonEncode(data);
    }
    final line = content.substring(task.start, task.end);
    final parsed = TaskMetadata.parseTerminal(line);
    if (parsed.metadata == null && line.contains('qp-task:')) {
      throw const StaleTask(
        'Repair unrecognized task metadata in the note before renaming.',
      );
    }
    final afterBracket = task.checkOffset + 2;
    final spacing = RegExp(
      r'^[ \t]*',
    ).firstMatch(content.substring(afterBracket, task.end))![0]!;
    final prefix = content.substring(task.start, afterBracket);
    final metadata = line.substring(parsed.text.length);
    return content.replaceRange(
      task.start,
      task.end,
      '$prefix${spacing.isEmpty ? ' ' : spacing}${_literal(text.trim())}$metadata',
    );
  }

  /// Deliberate deletion includes indented continuation and nested list items.
  /// Capture Undo continues to use the stricter [remove] operation below.
  static String delete(String content, TaskOccurrence task) {
    if (RichDocument.isJson(content)) {
      final data = jsonDecode(content) as Map<String, dynamic>;
      final blocks = data['blocks'] as List;
      final indent = blocks[task.start]['indent'] as int? ?? 0;
      var end = task.start + 1;
      while (end < blocks.length &&
          (blocks[end]['indent'] as int? ?? 0) > indent) {
        end++;
      }
      blocks.removeRange(task.start, end);
      return jsonEncode(data);
    }
    final base = _lineStructure(content.substring(task.start, task.end));
    var end = task.end;
    // Include the first line's own terminator, retaining the note's line endings.
    if (content.startsWith('\r\n', end)) {
      end += 2;
    } else if (content.startsWith('\n', end)) {
      end++;
    }
    for (final line in RegExp(r'[^\n]*(?:\n|$)').allMatches(content, end)) {
      if (line.start == line.end) break;
      final structure = _lineStructure(
        line[0]!.replaceFirst(RegExp(r'\r?\n$'), ''),
      );
      if (structure.blank) continue;
      if (structure.quotes != base.quotes || structure.indent <= base.indent) {
        break;
      }
      end = line.end;
    }
    return content.replaceRange(task.start, end, '');
  }

  static ({int quotes, int indent, bool blank}) _lineStructure(String line) {
    var quotes = 0;
    while (true) {
      final quote = RegExp(r'^[ \t]*> ?').firstMatch(line);
      if (quote == null) break;
      quotes++;
      line = line.substring(quote.end);
    }
    var indent = 0;
    for (final code in line.codeUnits) {
      if (code == 32) {
        indent++;
      } else if (code == 9) {
        indent += 4 - indent % 4;
      } else {
        break;
      }
    }
    return (quotes: quotes, indent: indent, blank: line.trim().isEmpty);
  }

  static String append(
    String content,
    String text,
    String captureId,
    TaskDate? date, {
    String? description,
  }) {
    if (!TaskMetadata.uuidPattern.hasMatch(captureId)) {
      throw const StaleTask(
        'Invalid capture identity. Reopen New task and try again.',
      );
    }
    if (text.trim().isEmpty || text.contains(RegExp(r'[\r\n\u2028\u2029]'))) {
      throw const StaleTask('Enter one task on a single line.');
    }
    final value = TaskMetadata.normalizeDescription(description);
    final existing = extract(
      content,
    ).where((t) => t.metadata?.id == captureId).toList();
    if (existing.isNotEmpty) {
      if (existing.length != 1 ||
          existing.single.text != text.trim() ||
          existing.single.completed ||
          existing.single.metadata?.due != date ||
          existing.single.description != value) {
        throw const StaleTask(
          'This capture was already saved and has since changed. Open its destination to inspect it.',
        );
      }
      return content;
    }
    final metadata = TaskMetadata(id: captureId, due: date, description: value);
    if (RichDocument.isJson(content)) {
      final data = jsonDecode(content) as Map<String, dynamic>;
      (data['blocks'] as List).add({
        'type': 'checklist_item',
        'id': const Uuid().v4(),
        'indent': 0,
        'isChecked': false,
        'spans': [
          {'text': text.trim()},
        ],
        'task': metadata.toJson(),
      });
      return jsonEncode(data);
    }
    // Escape inline syntax, keeping capture a single literal checklist node.
    final literal = _literal(text.trim());
    final nl = content.contains('\r\n') ? '\r\n' : '\n';
    return '$content${content.isEmpty || content.endsWith('\n') ? '' : nl}- [ ] $literal${metadata.comment}';
  }

  static String fingerprint(String content, TaskOccurrence task) {
    if (RichDocument.isJson(content)) {
      final block = (jsonDecode(content)['blocks'] as List)[task.start] as Map;
      return jsonEncode({...block}..remove('id'));
    }
    return content.substring(task.start, task.end);
  }

  static String remove(String content, TaskOccurrence task) {
    if (RichDocument.isJson(content)) {
      final data = jsonDecode(content) as Map<String, dynamic>;
      final blocks = data['blocks'] as List;
      if (task.start + 1 < blocks.length &&
          blocks[task.start + 1]['type'] == 'checklist_item' &&
          (blocks[task.start + 1]['indent'] as int? ?? 0) >
              (blocks[task.start]['indent'] as int? ?? 0)) {
        throw const StaleTask(
          'Undo is unavailable because the task has new children.',
        );
      }
      blocks.removeAt(task.start);
      return jsonEncode(data);
    }
    // Refuse to remove a task which acquired continuation content or children.
    final after = content.substring(task.end);
    final next = after.replaceFirst(RegExp(r'^\r?\n'), '').split('\n').first;
    if (next.isNotEmpty && RegExp(r'^[ \t]+\S').hasMatch(next)) {
      throw const StaleTask(
        'Undo is unavailable because the task has new content.',
      );
    }
    final suffix = after.startsWith('\r\n')
        ? 2
        : after.startsWith('\n')
        ? 1
        : 0;
    return content.replaceRange(task.start, task.end + suffix, '');
  }

  static String visibleMarkdown(String content) =>
      MarkdownChecklistHelper.withoutTaskMetadata(content);

  static String rekey(String content, {bool clearDates = false}) {
    if (RichDocument.isJson(content)) {
      final data = jsonDecode(content) as Map<String, dynamic>;
      var changed = false;
      for (final block in data['blocks'] as List) {
        if (block['type'] != 'checklist_item') continue;
        final old = TaskMetadata.fromJson(block['task']);
        if (old == null) continue;
        block['task'] = TaskMetadata(
          id: const Uuid().v4(),
          due: clearDates ? null : old.due,
          description: old.description,
        ).toJson();
        changed = true;
      }
      return changed ? jsonEncode(data) : content;
    }
    final tasks = extract(content);
    var result = content;
    for (final task in tasks.reversed) {
      if (task.metadata == null) continue;
      final fresh = TaskMetadata(
        id: const Uuid().v4(),
        due: clearDates ? null : task.metadata!.due,
        description: task.description,
      );
      final line = result.substring(task.start, task.end);
      result = result.replaceRange(
        task.start,
        task.end,
        '${TaskMetadata.parseTerminal(line).text}${fresh.comment}',
      );
    }
    return result;
  }
}
