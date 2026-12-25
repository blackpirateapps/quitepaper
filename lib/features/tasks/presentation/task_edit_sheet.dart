import 'package:flutter/material.dart';
import '../../../app/theme/app_colors.dart';
import '../../../app/theme/app_typography.dart';
import '../../../core/widgets/quiet_button.dart';
import '../application/task_service.dart';
import '../domain/task_document.dart';
import 'task_modal.dart';

Future<TaskCommit?> showTaskEdit(
  BuildContext context, {
  required String text,
  required String? description,
  required Future<TaskCommit> Function(String, String?) onSave,
}) => showTaskModal<TaskCommit>(
  context,
  (_) => _TaskEdit(
    text: text,
    description: description,
    onSave: (title, details) => onSave(title!, details),
  ),
);

Future<bool?> showTaskDescriptionEdit(
  BuildContext context, {
  required String? description,
  required Future<void> Function(String?) onSave,
}) => showTaskModal<bool>(
  context,
  (_) => _TaskEdit(
    description: description,
    onSave: (_, details) async {
      await onSave(details);
      return true;
    },
  ),
);

Future<bool?> showTaskDelete(
  BuildContext context,
  String text,
) => showTaskModal<bool>(
  context,
  (context) => TaskModal(
    title: 'Delete task?',
    subtitle: text,
    actions: Row(
      children: [
        Expanded(
          child: QuietButton(
            label: 'Cancel',
            variant: QuietButtonVariant.ghost,
            onPressed: () => Navigator.pop(context, false),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: QuietButton(
            label: 'Delete task',
            variant: QuietButtonVariant.destructive,
            onPressed: () => Navigator.pop(context, true),
          ),
        ),
      ],
    ),
    child: SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
      child: Text(
        'This removes the task and any nested items from the note. You can undo this change.',
        style: context.appTypography.body.copyWith(
          color: context.appColors.textSecondary,
        ),
      ),
    ),
  ),
);

class TaskDescriptionField extends StatelessWidget {
  const TaskDescriptionField({
    super.key,
    required this.controller,
    this.enabled = true,
    this.autofocus = false,
    this.error,
  });

  final TextEditingController controller;
  final bool enabled;
  final bool autofocus;
  final String? error;

  @override
  Widget build(BuildContext context) => TextField(
    controller: controller,
    enabled: enabled,
    autofocus: autofocus,
    minLines: 2,
    maxLines: 4,
    keyboardType: TextInputType.multiline,
    decoration: InputDecoration(
      labelText: 'Description (optional)',
      alignLabelWithHint: true,
      errorText: error,
    ),
  );
}

class _TaskEdit<T> extends StatefulWidget {
  const _TaskEdit({this.text, required this.description, required this.onSave});
  final String? text;
  final String? description;
  final Future<T> Function(String?, String?) onSave;
  @override
  State<_TaskEdit<T>> createState() => _TaskEditState<T>();
}

class _TaskEditState<T> extends State<_TaskEdit<T>> {
  late final text = widget.text == null
      ? null
      : TextEditingController(text: widget.text!.split('\n').first);
  late final description = TextEditingController(text: widget.description);
  bool busy = false;
  String? error;
  @override
  void dispose() {
    text?.dispose();
    description.dispose();
    super.dispose();
  }

  Future<void> save() async {
    if (busy ||
        text?.value.composing.isCollapsed == false ||
        !description.value.composing.isCollapsed) {
      return;
    }
    final title = text?.text;
    if (title != null &&
        ((title.trim().isEmpty && title != widget.text) ||
            title.contains(RegExp(r'[\r\n\u2028\u2029]')))) {
      setState(() => error = 'Enter a task name on a single line.');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final result = await widget.onSave(
        title,
        TaskMetadata.normalizeDescription(description.text),
      );
      if (mounted) Navigator.pop(context, result);
    } catch (e) {
      if (mounted) {
        setState(() {
          busy = false;
          error = e is StaleTask
              ? e.message
              : 'Could not save the task. Your draft is retained. Try again.';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => TaskModal(
    title: text == null ? 'Task description' : 'Edit task',
    busy: busy,
    actions: Row(
      children: [
        Expanded(
          child: QuietButton(
            label: 'Cancel',
            variant: QuietButtonVariant.ghost,
            onPressed: busy ? null : () => Navigator.pop(context),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: QuietButton(
            label: busy ? 'Saving…' : 'Save',
            isLoading: busy,
            variant: QuietButtonVariant.primary,
            onPressed: busy ? null : save,
          ),
        ),
      ],
    ),
    child: SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
      child: Column(
        children: [
          if (text != null) ...[
            TextField(
              controller: text,
              autofocus: true,
              enabled: !busy,
              maxLines: null,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => save(),
              decoration: InputDecoration(
                labelText: 'Task name',
                errorText: error,
              ),
            ),
            const SizedBox(height: 12),
          ],
          TaskDescriptionField(
            controller: description,
            enabled: !busy,
            autofocus: text == null,
            error: text == null ? error : null,
          ),
        ],
      ),
    ),
  );
}
