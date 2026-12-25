import '../../../domain/task_metadata.dart';
import '../../../../tasks/presentation/task_date_picker.dart';
import '../../../../tasks/presentation/task_edit_sheet.dart';
import '../../../../tasks/presentation/task_row_parts.dart';
import '../../../../tasks/domain/task_document.dart' show StaleTask;
import 'package:uuid/uuid.dart';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:quitepaper/app/theme/app_colors.dart';
import 'package:quitepaper/features/tags/domain/phosphor_icons.dart';
import 'package:super_editor/super_editor.dart';

import 'smart_task_controller.dart';

/// Custom [ComponentBuilder] for SuperEditor that renders smart checklists
/// using Quiet Paper's calm editorial style with Phosphor icons,
/// optically centered checkboxes, empty to-do placeholder ('New task...'),
/// auto-sorting on check/uncheck, smooth completion animations, and collapsible
/// completed items when count > 3.
class QuietTaskComponentBuilder implements ComponentBuilder {
  QuietTaskComponentBuilder(
    this._editor, {
    this.smartTaskController,
    this.placeholder = 'New task...',
    this.readOnly = false,
  });

  final Editor _editor;
  final SmartTaskController? smartTaskController;
  final String placeholder;
  final bool readOnly;

  @override
  TaskComponentViewModel? createViewModel(
    Document document,
    DocumentNode node,
  ) {
    if (node is! TaskNode) {
      return null;
    }

    final textDirection = getParagraphDirection(node.text.toPlainText());

    bool isCollapseSummary = false;
    bool isExpandedHeader = false;
    bool isHiddenInCollapse = false;
    int completedCount = 0;
    VoidCallback? onToggleCollapse;

    if (smartTaskController != null) {
      final block = SmartTaskController.findBlockForNode(document, node.id);
      if (block != null && block.hasCollapsibleCompleted) {
        completedCount = block.completedCount;
        final isExpanded = smartTaskController!.isBlockExpanded(block);
        final firstCompletedId = block.completedTasks.first.id;

        if (!isExpanded) {
          if (node.id == firstCompletedId) {
            isCollapseSummary = true;
            onToggleCollapse = () => smartTaskController!.toggleBlockExpansion(
              block,
              editor: _editor,
            );
          } else if (node.isComplete) {
            isHiddenInCollapse = true;
          }
        } else {
          if (node.id == firstCompletedId) {
            isExpandedHeader = true;
            onToggleCollapse = () => smartTaskController!.toggleBlockExpansion(
              block,
              editor: _editor,
            );
          }
        }
      }
    }

    final metadata = TaskMetadata.fromJson(node.metadata['qp-task']);
    return QuietTaskComponentViewModel(
      nodeId: node.id,
      createdAt: node.metadata[NodeMetadata.createdAt],
      padding: EdgeInsets.zero,
      indent: node.indent,
      isComplete: node.isComplete,
      setComplete: readOnly
          ? null
          : (bool isComplete) {
              if (smartTaskController != null) {
                smartTaskController!.toggleTaskCompletion(
                  editor: _editor,
                  nodeId: node.id,
                  isComplete: isComplete,
                );
              } else {
                _editor.execute([
                  ChangeTaskCompletionRequest(
                    nodeId: node.id,
                    isComplete: isComplete,
                  ),
                ]);
              }
            },
      text: node.text,
      textDirection: textDirection,
      textAlignment: textDirection == TextDirection.ltr
          ? TextAlign.left
          : TextAlign.right,
      textStyleBuilder: noStyleBuilder,
      selectionColor: const Color(0x00000000),
      isCollapseSummary: isCollapseSummary,
      isExpandedHeader: isExpandedHeader,
      isHiddenInCollapse: isHiddenInCollapse,
      completedCount: completedCount,
      onToggleCollapse: onToggleCollapse,
      placeholder: placeholder,
      taskMetadata: metadata,
      onSetDate: readOnly
          ? null
          : (date) {
              _updateMetadata(
                node.id,
                (live) => live?.due == metadata?.due && live?.due != date
                    ? (live ?? TaskMetadata(id: const Uuid().v4())).withDate(
                        date,
                      )
                    : null,
              );
            },
      onSetDescription: readOnly
          ? null
          : (description) {
              _updateMetadata(node.id, (live) {
                if (live?.description != metadata?.description) {
                  throw const StaleTask();
                }
                return live?.description == description
                    ? null
                    : (live ?? TaskMetadata(id: const Uuid().v4()))
                          .withDescription(description);
              });
            },
    );
  }

  void _updateMetadata(
    String nodeId,
    TaskMetadata? Function(TaskMetadata?) update,
  ) {
    final node = _editor.document.getNodeById(nodeId);
    if (node is! TaskNode) throw const StaleTask();
    final raw = node.metadata['qp-task'];
    final current = TaskMetadata.fromJson(raw);
    if (raw != null && current == null) {
      throw const StaleTask('Repair unsupported task metadata in Source mode.');
    }
    final next = update(current);
    if (next != null) {
      _editor.execute([
        ReplaceNodeRequest(
          existingNodeId: node.id,
          newNode: node.copyWithAddedMetadata({'qp-task': next.toJson()}),
        ),
      ]);
    }
  }

  @override
  Widget? createComponent(
    SingleColumnDocumentComponentContext componentContext,
    SingleColumnLayoutComponentViewModel componentViewModel,
  ) {
    if (componentViewModel is! QuietTaskComponentViewModel) {
      return null;
    }

    return QuietTaskComponent(
      key: componentContext.componentKey,
      viewModel: componentViewModel,
    );
  }
}

/// View model configuring the visual appearance and interaction of [QuietTaskComponent].
class QuietTaskComponentViewModel extends TaskComponentViewModel {
  QuietTaskComponentViewModel({
    required super.nodeId,
    super.createdAt,
    super.maxWidth,
    required super.padding,
    super.opacity = 1.0,
    super.indent = 0,
    super.indentCalculator,
    required super.isComplete,
    required super.setComplete,
    required super.text,
    required super.textStyleBuilder,
    super.inlineWidgetBuilders = const [],
    super.textDirection = TextDirection.ltr,
    super.textAlignment = TextAlign.left,
    super.maxLines,
    super.overflow = TextOverflow.clip,
    super.selection,
    required super.selectionColor,
    super.highlightWhenEmpty = false,
    this.isCollapseSummary = false,
    this.isExpandedHeader = false,
    this.isHiddenInCollapse = false,
    this.completedCount = 0,
    this.onToggleCollapse,
    this.placeholder = 'New task...',
    this.taskMetadata,
    this.onSetDate,
    this.onSetDescription,
  });

  final TaskMetadata? taskMetadata;
  final void Function(TaskDate?)? onSetDate;
  final void Function(String?)? onSetDescription;

  final bool isCollapseSummary;
  final bool isExpandedHeader;
  final bool isHiddenInCollapse;
  final int completedCount;
  final VoidCallback? onToggleCollapse;
  final String placeholder;

  @override
  QuietTaskComponentViewModel copy() {
    return QuietTaskComponentViewModel(
      taskMetadata: taskMetadata,
      onSetDate: onSetDate,
      onSetDescription: onSetDescription,
      nodeId: nodeId,
      createdAt: createdAt,
      maxWidth: maxWidth,
      padding: padding,
      opacity: opacity,
      indent: indent,
      indentCalculator: indentCalculator,
      isComplete: isComplete,
      setComplete: setComplete,
      text: text.copy(),
      textStyleBuilder: textStyleBuilder,
      inlineWidgetBuilders: inlineWidgetBuilders,
      textDirection: textDirection,
      textAlignment: textAlignment,
      maxLines: maxLines,
      overflow: overflow,
      selection: selection,
      selectionColor: selectionColor,
      highlightWhenEmpty: highlightWhenEmpty,
      isCollapseSummary: isCollapseSummary,
      isExpandedHeader: isExpandedHeader,
      isHiddenInCollapse: isHiddenInCollapse,
      completedCount: completedCount,
      onToggleCollapse: onToggleCollapse,
      placeholder: placeholder,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      super == other &&
          other is QuietTaskComponentViewModel &&
          runtimeType == other.runtimeType &&
          taskMetadata == other.taskMetadata &&
          (onSetDate == null) == (other.onSetDate == null) &&
          isCollapseSummary == other.isCollapseSummary &&
          isExpandedHeader == other.isExpandedHeader &&
          isHiddenInCollapse == other.isHiddenInCollapse &&
          completedCount == other.completedCount &&
          placeholder == other.placeholder;

  @override
  int get hashCode =>
      super.hashCode ^
      isCollapseSummary.hashCode ^
      isExpandedHeader.hashCode ^
      isHiddenInCollapse.hashCode ^
      completedCount.hashCode ^
      placeholder.hashCode;
}

/// A document component displaying an interactive checklist task
/// in Quiet Paper's aesthetic style with smooth completion animations.
class QuietTaskComponent extends StatefulWidget {
  const QuietTaskComponent({
    super.key,
    required this.viewModel,
    this.showDebugPaint = false,
  });

  final TaskComponentViewModel viewModel;
  final bool showDebugPaint;

  @override
  State<QuietTaskComponent> createState() => _QuietTaskComponentState();
}

class _QuietTaskComponentState extends State<QuietTaskComponent>
    with ProxyDocumentComponent<QuietTaskComponent>, ProxyTextComposable {
  final _textKey = GlobalKey();
  bool _isPendingAnimation = false;
  bool? _optimisticComplete;
  Timer? _completionTimer;

  @override
  GlobalKey<State<StatefulWidget>> get childDocumentComponentKey => _textKey;

  @override
  TextComposable get childTextComposable =>
      childDocumentComponentKey.currentState as TextComposable;

  @override
  void didUpdateWidget(QuietTaskComponent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.viewModel.isComplete != oldWidget.viewModel.isComplete) {
      _completionTimer?.cancel();
      _isPendingAnimation = false;
      _optimisticComplete = null;
    }
  }

  bool get _isFolded {
    final vm = widget.viewModel;
    return vm is QuietTaskComponentViewModel &&
        (vm.isHiddenInCollapse || vm.isCollapseSummary);
  }

  @override
  void dispose() {
    _completionTimer?.cancel();
    super.dispose();
  }

  // Every geometry entry point must agree that folded text has no layout.
  // Rect.zero alone doesn't protect keyboard navigation, selection handles or
  // the IME from querying a zero-width offstage paragraph.
  @override
  bool isVisualSelectionSupported() => !_isFolded;

  @override
  Rect getRectForPosition(NodePosition position) =>
      _isFolded ? Rect.zero : super.getRectForPosition(position);

  @override
  Rect getEdgeForPosition(NodePosition position) =>
      _isFolded ? Rect.zero : super.getEdgeForPosition(position);

  @override
  Offset getOffsetForPosition(NodePosition position) =>
      _isFolded ? Offset.zero : super.getOffsetForPosition(position);

  @override
  CaretGeometry getCaretForPosition(NodePosition position) {
    final rect = getRectForPosition(position);
    return CaretGeometry(x: rect.left, top: rect.top, bottom: rect.bottom);
  }

  @override
  Rect getRectForSelection(NodePosition base, NodePosition extent) =>
      _isFolded ? Rect.zero : super.getRectForSelection(base, extent);

  @override
  NodePosition? getPositionAtOffset(Offset offset) =>
      _isFolded ? null : super.getPositionAtOffset(offset);

  @override
  NodeSelection? getSelectionInRange(Offset base, Offset extent) =>
      _isFolded ? null : super.getSelectionInRange(base, extent);

  @override
  NodePosition? movePositionUp(NodePosition position) =>
      _isFolded ? null : super.movePositionUp(position);

  @override
  NodePosition? movePositionDown(NodePosition position) =>
      _isFolded ? null : super.movePositionDown(position);

  bool get _isEffectiveComplete =>
      _optimisticComplete ?? widget.viewModel.isComplete;

  TextStyle _computeStyles(Set<Attribution> attributions) {
    final style = widget.viewModel.textStyleBuilder(attributions);
    final title = taskTitleStyle(
      context,
      completed: _isEffectiveComplete,
      fontSize: style.fontSize,
    );
    return style.copyWith(
      fontFamily: attributions.contains(codeAttribution)
          ? style.fontFamily
          : title.fontFamily,
      fontFamilyFallback: title.fontFamilyFallback ?? style.fontFamilyFallback,
      height: title.height,
      color: _isEffectiveComplete ? title.color : style.color ?? title.color,
      decorationThickness: title.decorationThickness,
      decoration: _isEffectiveComplete
          ? TextDecoration.combine([
              TextDecoration.lineThrough,
              if (style.decoration != null) style.decoration!,
            ])
          : style.decoration,
    );
  }

  void _onCheckboxTap() {
    if (widget.viewModel.setComplete == null) return;
    final targetComplete = !_isEffectiveComplete;

    setState(() {
      _isPendingAnimation = true;
      _optimisticComplete = targetComplete;
    });

    // Coalesce rapid toggles; only the final visible state becomes an edit.
    _completionTimer?.cancel();
    _completionTimer = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      widget.viewModel.setComplete!(targetComplete);
      if (mounted) {
        setState(() {
          _isPendingAnimation = false;
          _optimisticComplete = null;
        });
      }
    });
  }

  Widget _buildSummaryHeader({
    required BuildContext context,
    required AppColors colors,
    required int count,
    required bool isExpanded,
    required VoidCallback? onTap,
  }) {
    return Semantics(
      expanded: isExpanded,
      child: InkWell(
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: colors.divider)),
          ),
          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
          child: Row(
            children: [
              Icon(
                PhosphorIconsRegular.checkCircle,
                size: 17,
                color: colors.accent,
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  '$count completed items',
                  style: Theme.of(
                    context,
                  ).textTheme.bodyMedium?.copyWith(color: colors.textSecondary),
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                isExpanded
                    ? PhosphorIconsBold.caretDown
                    : PhosphorIconsBold.caretRight,
                size: 13,
                color: colors.iconSecondary,
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildTaskRow(BuildContext context, AppColors colors) {
    final quietVm = widget.viewModel is QuietTaskComponentViewModel
        ? widget.viewModel as QuietTaskComponentViewModel
        : null;
    final metadata = quietVm?.taskMetadata;
    return Directionality(
      textDirection: widget.viewModel.textDirection,
      child: AnimatedOpacity(
        opacity: _isPendingAnimation ? 0.35 : 1.0,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut,
        child: Stack(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: LayoutBuilder(
                builder: (context, constraints) => Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: widget.viewModel
                          .indentCalculator(
                            widget.viewModel.textStyleBuilder({}),
                            widget.viewModel.indent,
                          )
                          .clamp(0.0, constraints.maxWidth / 3),
                    ),
                    TaskCheckbox(
                      completed: _isEffectiveComplete,
                      title: widget.viewModel.text.toPlainText(),
                      onPressed: widget.viewModel.setComplete == null
                          ? null
                          : _onCheckboxTap,
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Stack(
                              fit: StackFit.passthrough,
                              alignment: AlignmentDirectional.topStart,
                              children: [
                                if (widget.viewModel.text.isEmpty)
                                  IgnorePointer(
                                    child: Text(
                                      quietVm?.placeholder ?? 'New task...',
                                      style: _computeStyles({}).copyWith(
                                        color: colors.textTertiary.withValues(
                                          alpha: 0.5,
                                        ),
                                      ),
                                    ),
                                  ),
                                TextComponent(
                                  key: _textKey,
                                  text: widget.viewModel.text,
                                  textDirection: widget.viewModel.textDirection,
                                  textAlign: widget.viewModel.textAlignment,
                                  maxLines: widget.viewModel.maxLines,
                                  overflow: widget.viewModel.overflow,
                                  textStyleBuilder: _computeStyles,
                                  inlineWidgetBuilders:
                                      widget.viewModel.inlineWidgetBuilders,
                                  textSelection: widget.viewModel.selection,
                                  selectionColor:
                                      widget.viewModel.selectionColor,
                                  highlightWhenEmpty:
                                      widget.viewModel.highlightWhenEmpty,
                                  underlines: widget.viewModel
                                      .createUnderlines(),
                                  showDebugPaint: widget.showDebugPaint,
                                ),
                              ],
                            ),
                            TaskDescription(metadata?.description),
                          ],
                        ),
                      ),
                    ),
                    if (quietVm?.onSetDescription case final setDescription?)
                      TaskRowAction(
                        icon: PhosphorIconsRegular.pencilSimple,
                        tooltip: metadata?.description == null
                            ? 'Add description'
                            : 'Edit description',
                        onPressed: () => showTaskDescriptionEdit(
                          context,
                          description: metadata?.description,
                          onSave: (value) async {
                            if (!mounted) throw const StaleTask();
                            setDescription(value);
                          },
                        ),
                      ),
                    if (quietVm?.onSetDate != null || metadata?.due != null)
                      TaskScheduleButton(
                        due: metadata?.due,
                        onPressed: quietVm?.onSetDate == null
                            ? null
                            : () => _editDate(quietVm!),
                      ),
                  ],
                ),
              ),
            ),
            // A painted container intercepts the editor's document gestures.
            PositionedDirectional(
              start: 0,
              end: 0,
              bottom: 0,
              child: IgnorePointer(
                child: Divider(height: 1, color: colors.divider),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _editDate(QuietTaskComponentViewModel task) async {
    final picked = await showTaskDatePicker(
      context,
      today: TaskDate.local(DateTime.now()),
      current: task.taskMetadata?.due,
      taskTitle: task.text.toPlainText(),
    );
    if (picked == null || !mounted) return;
    try {
      task.onSetDate?.call(picked.value);
    } on StaleTask catch (error) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(error.message)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final quietVm = widget.viewModel is QuietTaskComponentViewModel
        ? widget.viewModel as QuietTaskComponentViewModel
        : null;

    // Keep one stable text subtree across folding transitions. Offstage lays
    // it out at the real column width, while contributing zero document height.
    // Animating document height invalidates caret geometry between frames.
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (quietVm != null &&
            (quietVm.isCollapseSummary || quietVm.isExpandedHeader))
          _buildSummaryHeader(
            context: context,
            colors: colors,
            count: quietVm.completedCount,
            isExpanded: quietVm.isExpandedHeader,
            onTap: quietVm.onToggleCollapse,
          ),
        Offstage(
          offstage: _isFolded,
          child: ExcludeFocus(
            excluding: _isFolded,
            child: _buildTaskRow(context, colors),
          ),
        ),
      ],
    );
  }
}

/// A specialized [DocumentNodeMarkdownSerializer] for [TaskNode]s that ensures
/// a blank line before following non-task nodes (such as [ParagraphNode]s).
///
/// In CommonMark, a list item followed immediately by a line of text without
/// an empty line is parsed as a lazy multiline continuation of the list item.
/// By appending a trailing newline when the following node is not a task or list item,
/// this serializer guarantees a blank line (`\n\n`) is written between the checklist
/// and the following paragraph.
class QuietTaskNodeSerializer
    extends NodeTypedDocumentNodeMarkdownSerializer<TaskNode> {
  const QuietTaskNodeSerializer();

  @override
  String doSerialization(
    Document document,
    TaskNode node, {
    NodeSelection? selection,
  }) {
    if (selection != null && selection is! TextNodeSelection) {
      return '';
    }
    final textSelection = selection as TextNodeSelection?;
    if (textSelection != null && textSelection.isCollapsed) {
      return '';
    }
    final textToConvert = textSelection != null
        ? node.text.copyText(textSelection.start, textSelection.end)
        : node.text;

    final markdownText = textToConvert.toMarkdown();
    final indent = '  ' * node.indent;
    final taskMarkdown =
        '${node.metadata['qp-task-prefix'] ?? '$indent- '}[${node.isComplete ? 'x' : ' '}] $markdownText${textSelection == null ? TaskMetadata.fromJson(node.metadata['qp-task'])?.comment ?? '' : ''}';

    final nodeIndex = document.getNodeIndexById(node.id);
    final isFollowedByNonList =
        nodeIndex < document.nodeCount - 1 &&
        document.getNodeAt(nodeIndex + 1) is! TaskNode &&
        document.getNodeAt(nodeIndex + 1) is! ListItemNode;

    if (isFollowedByNonList) {
      return '$taskMarkdown\n';
    }

    return taskMarkdown;
  }
}
