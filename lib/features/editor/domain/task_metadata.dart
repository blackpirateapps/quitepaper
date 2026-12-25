import 'dart:convert';

/// A calendar value, never an instant. Arithmetic uses calendar constructors.
class TaskDate implements Comparable<TaskDate> {
  const TaskDate._(this.year, this.month, this.day);
  final int year;
  final int month;
  final int day;

  static TaskDate? tryParse(String? value) {
    if (value == null || !RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value)) {
      return null;
    }
    final y = int.parse(value.substring(0, 4));
    final m = int.parse(value.substring(5, 7));
    final d = int.parse(value.substring(8, 10));
    final date = DateTime(y, m, d);
    if (y < 1 || date.year != y || date.month != m || date.day != d) {
      return null;
    }
    return TaskDate._(y, m, d);
  }

  factory TaskDate.local(DateTime value) =>
      TaskDate._(value.year, value.month, value.day);
  DateTime get calendar => DateTime(year, month, day);
  TaskDate addDays(int days) =>
      TaskDate.local(DateTime(year, month, day + days));
  @override
  String toString() =>
      '${year.toString().padLeft(4, '0')}-${month.toString().padLeft(2, '0')}-${day.toString().padLeft(2, '0')}';
  @override
  int compareTo(TaskDate other) {
    final y = year.compareTo(other.year);
    if (y != 0) return y;
    final m = month.compareTo(other.month);
    return m != 0 ? m : day.compareTo(other.day);
  }

  @override
  bool operator ==(Object other) =>
      other is TaskDate &&
      year == other.year &&
      month == other.month &&
      day == other.day;
  @override
  int get hashCode => Object.hash(year, month, day);
}

/// Versioned metadata on the actual checklist item, independent of editor IDs.
class TaskMetadata {
  const TaskMetadata({required this.id, this.due, this.description});
  final String id;
  final TaskDate? due;
  final String? description;
  static final uuidPattern = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$',
  );
  static final _comment = RegExp(
    r' <!-- qp-task:v1 id=([0-9a-fA-F-]+)(?: due=(\d{4}-\d{2}-\d{2}))?(?: desc=([A-Za-z0-9+/]+={0,2}))? -->$',
  );
  static String? normalizeDescription(String? value) {
    final text = value?.replaceAll(RegExp(r'\r\n?'), '\n').trim();
    return text == null || text.isEmpty ? null : text;
  }

  static TaskMetadata? fromJson(dynamic value) {
    if (value is! Map ||
        value['v'] != 1 ||
        value['id'] is! String ||
        !uuidPattern.hasMatch(value['id'] as String) ||
        value.keys.any((k) => !['v', 'id', 'due', 'description'].contains(k))) {
      return null;
    }
    final due = value['due'];
    final description = value['description'];
    if (due != null && (due is! String || TaskDate.tryParse(due) == null)) {
      return null;
    }
    if (description != null && description is! String) return null;
    return TaskMetadata(
      id: (value['id'] as String).toLowerCase(),
      due: TaskDate.tryParse(due as String?),
      description: normalizeDescription(description as String?),
    );
  }

  /// Call only on the first physical line of a structurally recognized task.
  /// Inline code, escaped '<', and other comments cannot bind metadata.
  static ({String text, TaskMetadata? metadata}) parseTerminal(String text) {
    final match = _comment.firstMatch(text);
    if (match == null) return (text: text, metadata: null);
    final prefix = text.substring(0, match.start);
    if (!uuidPattern.hasMatch(match[1]!) ||
        (match[2] != null && TaskDate.tryParse(match[2]) == null)) {
      return (text: text, metadata: null);
    }
    // Conservative inline-code recognition: a terminal marker inside any open
    // backtick run is literal. Runs must close at their original width.
    int? open;
    for (final run in RegExp(r'(?<!\\)`+').allMatches(prefix)) {
      if (open == null) {
        open = run[0]!.length;
      } else if (open == run[0]!.length) {
        open = null;
      }
    }
    final trailingSlashes = RegExp(r'\\+$').firstMatch(prefix)?.group(0);
    if (open != null ||
        prefix.contains('<!--') ||
        trailingSlashes?.length.isOdd == true) {
      return (text: text, metadata: null);
    }
    String? description;
    if (match[3] case final encoded?) {
      try {
        description = normalizeDescription(utf8.decode(base64.decode(encoded)));
        if (description == null) return (text: text, metadata: null);
      } on FormatException {
        return (text: text, metadata: null);
      }
    }
    return (
      text: prefix,
      metadata: TaskMetadata(
        id: match[1]!.toLowerCase(),
        due: TaskDate.tryParse(match[2]),
        description: description,
      ),
    );
  }

  Map<String, Object> toJson() => {
    'v': 1,
    'id': id,
    if (due != null) 'due': due.toString(),
    'description': ?description,
  };
  // Base64 keeps multiline UTF-8 and arbitrary punctuation on one comment line.
  String get comment {
    final encoded = description == null
        ? ''
        : ' desc=${base64.encode(utf8.encode(description!))}';
    return ' <!-- qp-task:v1 id=$id${due == null ? '' : ' due=$due'}$encoded -->';
  }

  TaskMetadata withDate(TaskDate? date) =>
      TaskMetadata(id: id, due: date, description: description);

  TaskMetadata withDescription(String? value) =>
      TaskMetadata(id: id, due: due, description: normalizeDescription(value));

  @override
  bool operator ==(Object other) =>
      other is TaskMetadata &&
      id == other.id &&
      due == other.due &&
      description == other.description;
  @override
  int get hashCode => Object.hash(id, due, description);
}
