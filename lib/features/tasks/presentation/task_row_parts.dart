import 'package:flutter/material.dart';

import '../../../app/theme/app_colors.dart';
import '../../../app/theme/app_typography.dart';
import '../../editor/domain/task_metadata.dart';
import '../../tags/domain/phosphor_icons.dart';

TextStyle taskTitleStyle(
  BuildContext context, {
  required bool completed,
  double? fontSize,
}) {
  final colors = context.appColors;
  final body = context.appTypography.bodyLarge;
  return body.copyWith(
    fontFamily: body.fontFamily ?? 'sans-serif',
    fontSize: fontSize,
    height: 1.3,
    color: completed
        ? Color.lerp(colors.textPrimary, colors.textSecondary, 0.6)
        : colors.textPrimary,
    decoration: completed ? TextDecoration.lineThrough : TextDecoration.none,
    decorationThickness: completed ? 0.85 : null,
  );
}

TextStyle taskDescriptionStyle(BuildContext context) =>
    context.appTypography.bodySmall.copyWith(
      color: context.appColors.textSecondary,
      decoration: TextDecoration.none,
    );

IconData taskCheckboxIcon(bool completed) =>
    completed ? PhosphorIconsFill.checkCircle : PhosphorIconsRegular.circle;

class TaskDescription extends StatelessWidget {
  const TaskDescription(this.text, {super.key});

  final String? text;

  @override
  Widget build(BuildContext context) {
    final value = text;
    if (value == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 2),
      child: Text(value, style: taskDescriptionStyle(context)),
    );
  }
}

class TaskCheckbox extends StatelessWidget {
  const TaskCheckbox({
    super.key,
    required this.completed,
    required this.onPressed,
    this.title = '',
  });

  final bool completed;
  final VoidCallback? onPressed;
  final String title;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final action = completed ? 'Reopen task' : 'Complete task';
    return Semantics(
      checked: completed,
      child: IconButton(
        tooltip: onPressed == null
            ? (completed ? 'Completed task' : 'Open task')
            : title.isEmpty
            ? action
            : '$action: $title',
        onPressed: onPressed,
        style: IconButton.styleFrom(
          foregroundColor: completed ? colors.accent : colors.iconSecondary,
          padding: EdgeInsets.zero,
          minimumSize: const Size.square(40),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        icon: Icon(
          taskCheckboxIcon(completed),
          size: 22,
          color: onPressed == null
              ? (completed ? colors.accent : colors.iconSecondary)
              : null,
        ),
      ),
    );
  }
}

class TaskScheduleButton extends StatelessWidget {
  const TaskScheduleButton({
    super.key,
    required this.due,
    required this.onPressed,
    this.label,
  });

  final TaskDate? due;
  final VoidCallback? onPressed;
  final String? label;

  @override
  Widget build(BuildContext context) => TaskRowAction(
    icon: PhosphorIconsRegular.calendarBlank,
    tooltip: label ?? (due == null ? 'Add due date' : 'Due $due'),
    emphasized: due != null,
    onPressed: onPressed,
  );
}

class TaskRowAction extends StatelessWidget {
  const TaskRowAction({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.emphasized = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final bool emphasized;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: tooltip,
    onPressed: onPressed,
    style: IconButton.styleFrom(
      foregroundColor: emphasized
          ? context.appColors.accent
          : context.appColors.iconSecondary,
      padding: EdgeInsets.zero,
      minimumSize: const Size(36, 40),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    ),
    icon: Icon(icon, size: 18),
  );
}
