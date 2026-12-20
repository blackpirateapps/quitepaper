import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../../app/theme/app_spacing.dart';
import '../../domain/rich_block.dart';
import '../../domain/rich_document.dart';
import '../../domain/document_selection.dart';
import '../../application/rich_document_controller.dart';
import 'rich_attachment_block.dart';
import 'rich_checklist_editor.dart';
import 'rich_code_block.dart';
import 'rich_editor_text_target.dart';
import 'rich_image_block.dart';
import 'rich_link_preview_block.dart';
import 'rich_table_editor.dart';
import 'rich_text_editor.dart';

/// Complete editorial continuous writing surface for Quiet Paper's Visual mode.
///
/// Seamlessly composes continuous text editors with specialized non-text elements
/// (tables, code blocks, images, dividers) while preserving a calm, unified writing canvas.
class RichEditorSurface extends StatefulWidget {
  const RichEditorSurface({
    super.key,
    required this.controller,
    required this.focusNode,
    this.readOnly = false,
    this.hintText = 'Start writing...',
    this.searchMatches = const [],
    this.activeSearchIndex = 0,
    this.noteId,
    this.onActiveTargetChanged,
    this.onChanged,
    this.onKeyEvent,
    this.onPaste,
  });

  final RichDocumentController controller;
  final FocusNode focusNode;
  final bool readOnly;
  final String hintText;
  final List<TextRange> searchMatches;
  final int activeSearchIndex;

  TextRange? get activeSearchMatch => searchMatches.elementAtOrNull(activeSearchIndex);

  /// Owning note id, used to resolve encrypted `qp://asset` images and provide
  /// gallery context to embedded cards.
  final String? noteId;
  final void Function(TextEditingController controller, FocusNode focusNode)? onActiveTargetChanged;
  final ValueChanged<String>? onChanged;
  final FocusOnKeyEventCallback? onKeyEvent;
  final VoidCallback? onPaste;

  @override
  State<RichEditorSurface> createState() => RichEditorSurfaceState();
}

class RichEditorSurfaceState extends State<RichEditorSurface> {
  final Map<String, FocusNode> _segmentFocusNodes = {};
  final Map<String, FocusNode> _textTargets = {};
  final Map<FocusNode, RichEditorTextTarget> _fields = {};
  final Map<int, RichEditorTextTarget> _fieldsByBlock = {};
  final _selectionPaintKey = GlobalKey();
  int? _dragPointer;
  RichEditorTextTarget? _dragOrigin;
  RichDocumentPosition? _dragBase;
  bool _dragCrossedFields = false;
  late RichDocumentSelection _lastSelection;
  Type? _lastSelectionBlockType;
  RichDocument? _lastBuiltDocument;

  bool focusAtSelection() {
    final field = _fieldsByBlock[widget.controller.selection.extent.blockIndex];
    if (field == null || widget.readOnly) return false;
    field.focusNode.requestFocus();
    return true;
  }

  FocusNode _focusFor(String blockId) =>
      _segmentFocusNodes.putIfAbsent(blockId, () => FocusNode());
  @override
  void initState() {
    super.initState();
    _lastSelection = widget.controller.selection;
    _lastSelectionBlockType = widget.controller.document.blocks
        .where((block) => block.id == _lastSelection.extent.blockId)
        .firstOrNull?.runtimeType;
    widget.controller.addListener(_onControllerChanged);
    _revealActiveMatch();
  }

  @override
  void didUpdateWidget(RichEditorSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
    }
    if (oldWidget.activeSearchMatch != widget.activeSearchMatch) {
      _revealActiveMatch();
    }
  }

  void _revealActiveMatch() {
    final match = widget.activeSearchMatch;
    if (match == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || widget.activeSearchMatch != match) return;
      final position = widget.controller.document.documentPositionAtGlobalOffset(match.start);
      final field = _fieldsByBlock[position.blockIndex];
      final editable = field?.editable;
      final start = field?.toField(position);
      final length = editable?.text?.toPlainText().length ?? 0;
      if (editable == null || start == null || start + match.end - match.start > length) return;
      final boxes = editable.getBoxesForSelection(
        TextSelection(baseOffset: start, extentOffset: start + match.end - match.start),
      );
      if (boxes.isNotEmpty) {
        editable.showOnScreen(
          rect: boxes.first.toRect().inflate(12),
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeInOut,
        );
      }
    });
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    for (final node in _segmentFocusNodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final selection = widget.controller.selection;
    final documentSelectionChanged =
        selection.isDocumentWide != _lastSelection.isDocumentWide;
    final blockType = widget.controller.document.blocks
        .where((block) => block.id == selection.extent.blockId)
        .firstOrNull?.runtimeType;
    if (selection != _lastSelection || blockType != _lastSelectionBlockType) {
      _lastSelection = selection;
      _lastSelectionBlockType = blockType;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || widget.readOnly || selection.isDocumentWide ||
            widget.controller.selection != selection) {
          return;
        }
        // Structural edits can move the caret from a checklist into a newly
        // created paragraph. Focus it after its field has been mounted.
        final node = _textTargets[selection.extent.blockId];
        if (node != null && !node.hasFocus) node.requestFocus();
      });
    }
    // Checklist rows own selection and focus. Rebuilding the entire surface on
    // every arrow/caret change needlessly lays out hundreds of editable fields.
    if (blockType == ChecklistItemBlock && !selection.isDocumentWide &&
        !documentSelectionChanged &&
        identical(widget.controller.document, _lastBuiltDocument)) {
      return;
    }
    setState(() {});
  }

  void _registerField(RichEditorTextTarget target) {
    _fields[target.focusNode] = target;
    for (var index = target.firstBlock; index <= target.lastBlock; index++) {
      _fieldsByBlock[index] = target;
    }
  }

  KeyEventResult _handleFieldKey(FocusNode node, KeyEvent event) {
    final result = widget.onKeyEvent?.call(node, event) ?? KeyEventResult.ignored;
    if (result != KeyEventResult.ignored ||
        (event is! KeyDownEvent && event is! KeyRepeatEvent)) {
      return result;
    }
    final keys = HardwareKeyboard.instance;
    final shortcut = (keys.isControlPressed || keys.isMetaPressed) &&
        !keys.isShiftPressed && !keys.isAltPressed;
    final key = event.logicalKey;
    final controller = widget.controller;
    if (!keys.isControlPressed && !keys.isMetaPressed &&
        !keys.isShiftPressed && !keys.isAltPressed &&
        _moveCaretAcrossFields(key)) {
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (shortcut && key == LogicalKeyboardKey.keyA) {
      controller.selectEntireDocument();
      return KeyEventResult.handled;
    }
    if (!controller.hasDocumentSelection) return KeyEventResult.ignored;
    if (shortcut && (key == LogicalKeyboardKey.keyC || key == LogicalKeyboardKey.keyX)) {
      if (key == LogicalKeyboardKey.keyX && widget.readOnly) {
        return KeyEventResult.handled;
      }
      Clipboard.setData(ClipboardData(text: controller.selectedDocumentText));
      if (key == LogicalKeyboardKey.keyX) controller.deleteDocumentSelection();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.backspace || key == LogicalKeyboardKey.delete) {
      if (!widget.readOnly) controller.deleteDocumentSelection();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      if (!widget.readOnly) controller.replaceDocumentSelectionText('\n');
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  bool _moveCaretAcrossFields(LogicalKeyboardKey key) {
    final vertical =
        key == LogicalKeyboardKey.arrowUp || key == LogicalKeyboardKey.arrowDown;
    final horizontal =
        key == LogicalKeyboardKey.arrowLeft || key == LogicalKeyboardKey.arrowRight;
    if (!horizontal && !vertical) return false;
    final controller = widget.controller;
    final backwards = vertical
        ? key == LogicalKeyboardKey.arrowUp
        : (key == LogicalKeyboardKey.arrowLeft) ==
            (Directionality.of(context) == TextDirection.ltr);
    if (controller.hasDocumentSelection) {
      final selection = controller.selection;
      controller.updateSelection(RichDocumentSelection.collapsed(
        backwards ? selection.start : selection.end,
      ));
      return true;
    }
    if (widget.readOnly) return false;

    final origin = _fields[FocusManager.instance.primaryFocus];
    final editable = origin?.editable;
    final selection = editable?.selection;
    if (origin == null || editable == null || selection == null ||
        !selection.isValid || !selection.isCollapsed) {
      return false;
    }
    final current = selection.extent;
    if (vertical) {
      final run = editable.startVerticalCaretMovement(current);
      if (backwards ? run.movePrevious() : run.moveNext()) return false;
    } else if (current.offset !=
        (backwards ? 0 : editable.text?.toPlainText().length)) {
      // Visual list markers occupy field offsets but have no caret stops.
      final first = origin.toDocument(0);
      if (!backwards || first == null || current.offset != origin.toField(first)) {
        return false;
      }
    }

    RichEditorTextTarget? destination;
    for (final field in _fields.values) {
      if (backwards) {
        if (field.lastBlock < origin.firstBlock &&
            (destination == null || field.lastBlock > destination.lastBlock)) {
          destination = field;
        }
      } else if (field.firstBlock > origin.lastBlock &&
          (destination == null || field.firstBlock < destination.firstBlock)) {
        destination = field;
      }
    }
    if (destination == null) return false;
    final blocks = controller.document.blocks;
    final originBoundary = backwards ? origin.firstBlock : origin.lastBlock;
    final destinationBoundary = backwards ? destination.lastBlock : destination.firstBlock;
    if (vertical && (destinationBoundary - originBoundary).abs() == 1 &&
        blocks[originBoundary] is ChecklistItemBlock &&
        blocks[destinationBoundary] is ChecklistItemBlock) {
      // Contiguous checklist rows reuse the existing native input connection.
      return false;
    }

    final destEditable = destination.editable;
    if (destEditable == null) return false;
    var offset = backwards ? destEditable.text?.toPlainText().length ?? 0 : 0;
    if (vertical) {
      final caret = editable.getLocalRectForCaret(current);
      final edge = destEditable.getLocalRectForCaret(TextPosition(offset: offset));
      offset = destEditable.getPositionForPoint(Offset(
        editable.localToGlobal(caret.center).dx,
        destEditable.localToGlobal(edge.center).dy,
      )).offset;
    }
    final position = destination.toDocument(offset);
    if (position == null) return false;
    controller.updateSelection(RichDocumentSelection.collapsed(position));
    return true;
  }

  ({RichEditorTextTarget target, RichDocumentPosition position})? _positionAt(
    Offset globalPosition, {
    required bool insideField,
  }) {
    RichEditorTextTarget? closest;
    var distance = double.infinity;
    for (final target in _fields.values) {
      final render = target.editable;
      if (render == null || !render.hasSize) continue;
      final local = render.globalToLocal(globalPosition);
      if ((Offset.zero & render.size).contains(local)) {
        final position = target.toDocument(render.getPositionForPoint(globalPosition).offset);
        return position == null ? null : (target: target, position: position);
      }
      if (insideField) continue;
      final gap = local.dy < 0 ? -local.dy : (local.dy - render.size.height).clamp(0.0, double.infinity);
      if (gap < distance) {
        closest = target;
        distance = gap;
      }
    }
    final render = closest?.editable;
    if (closest == null || render == null) return null;
    final position = closest.toDocument(render.getPositionForPoint(globalPosition).offset);
    return position == null ? null : (target: closest, position: position);
  }

  void _startDrag(PointerDownEvent event) {
    final hit = _positionAt(event.position, insideField: true);
    if (widget.controller.hasDocumentSelection) {
      final position = hit?.position ?? widget.controller.selection.extent;
      widget.controller.updateSelection(RichDocumentSelection.collapsed(position));
    }
    if (event.kind != PointerDeviceKind.mouse ||
        event.buttons != kPrimaryMouseButton || hit == null) {
      return;
    }
    _dragPointer = event.pointer;
    _dragOrigin = hit.target;
    _dragBase = hit.position;
    _dragCrossedFields = false;
  }

  void _updateDrag(PointerEvent event) {
    if (event.pointer != _dragPointer) return;
    final hit = _positionAt(event.position, insideField: false);
    if (hit == null || _dragBase == null) return;
    final crossed = hit.target.focusNode != _dragOrigin?.focusNode;
    if (!_dragCrossedFields && !crossed) return;
    _dragCrossedFields = true;
    widget.controller.updateSelection(RichDocumentSelection(
      base: _dragBase!,
      extent: hit.position,
      isDocumentWide: crossed,
    ));
  }

  void _endDrag(PointerEvent event) {
    if (event.pointer != _dragPointer) return;
    if (event is PointerUpEvent && _dragCrossedFields) _updateDrag(event);
    _dragPointer = null;
    _dragOrigin = null;
    _dragBase = null;
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    _lastBuiltDocument = widget.controller.document;
    final blocks = widget.controller.document.blocks;
    _textTargets.clear();
    _fields.clear();
    _fieldsByBlock.clear();

    // Segmented layout: Group contiguous text blocks around non-text and checklist elements
    final segments = <Widget>[];
    final currentTextIndices = <int>[];
    final currentChecklistIndices = <int>[];

    void flushTextSegment() {
      if (currentTextIndices.isNotEmpty) {
        final indicesCopy = List<int>.from(currentTextIndices);
        final node = indicesCopy.first == 0
            ? widget.focusNode
            : _focusFor(blocks[indicesCopy.first].id);
        for (final index in indicesCopy) {
          _textTargets[blocks[index].id] = node;
        }
        segments.add(
          RichTextEditor(
            key: ValueKey('text_segment_${blocks[indicesCopy.first].id}'),
            controller: widget.controller,
            focusNode: node,
            blockIndices: indicesCopy,
            readOnly: widget.readOnly,
            hintText: indicesCopy.first == 0 ? widget.hintText : '',
            onActiveTargetChanged: widget.onActiveTargetChanged,
            onChanged: widget.onChanged,
            onKeyEvent: _handleFieldKey,
            onPaste: widget.onPaste,
            onTextTarget: _registerField,
          ),
        );
        currentTextIndices.clear();
      }
    }

    void flushChecklistSegment() {
      if (currentChecklistIndices.isNotEmpty) {
        final indicesCopy = List<int>.from(currentChecklistIndices);
        segments.add(
          RichChecklistEditor(
            key: ValueKey('checklist_segment_${blocks[indicesCopy.first].id}'),
            focusNode: indicesCopy.first == 0 ? widget.focusNode : null,
            controller: widget.controller,
            blockIndices: indicesCopy,
            readOnly: widget.readOnly,
            onActiveTargetChanged: widget.onActiveTargetChanged,
            onChanged: widget.onChanged,
            onKeyEvent: _handleFieldKey,
            onPaste: widget.onPaste,
            onTextTarget: _registerField,
          ),
        );
        currentChecklistIndices.clear();
      }
    }

    for (var i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      if (block is ChecklistItemBlock) {
        flushTextSegment();
        currentChecklistIndices.add(i);
      } else if (block.isTextBlock) {
        flushChecklistSegment();
        currentTextIndices.add(i);
      } else {
        flushTextSegment();
        flushChecklistSegment();

        if (block is TableBlock) {
          segments.add(
            RichTableEditor(
              key: ValueKey(block.id),
              block: block,
              blockIndex: i,
              controller: widget.controller,
              readOnly: widget.readOnly,
            ),
          );
        } else if (block is CodeBlock) {
          final node = _focusFor(block.id);
          _textTargets[block.id] = node;
          segments.add(
            RichCodeBlock(
              key: ValueKey(block.id),
              block: block,
              blockIndex: i,
              controller: widget.controller,
              focusNode: node,
              onActiveTargetChanged: widget.onActiveTargetChanged,
              readOnly: widget.readOnly,
              onTextTarget: _registerField,
              onKeyEvent: _handleFieldKey,
            ),
          );
        } else if (block is ImageBlock) {
          segments.add(
            RichImageBlock(
              key: ValueKey(block.id),
              block: block,
              blockIndex: i,
              controller: widget.controller,
              readOnly: widget.readOnly,
              noteId: widget.noteId,
            ),
          );
        } else if (block is AttachmentBlock) {
          segments.add(
            RichAttachmentBlock(
              key: ValueKey(block.id),
              block: block,
              blockIndex: i,
              controller: widget.controller,
              readOnly: widget.readOnly,
            ),
          );
        } else if (block is LinkPreviewBlock) {
          segments.add(
            RichLinkPreviewBlock(
              key: ValueKey(block.id),
              block: block,
              blockIndex: i,
              controller: widget.controller,
              readOnly: widget.readOnly,
              noteId: widget.noteId,
            ),
          );
        } else if (block is HorizontalRuleBlock) {
          segments.add(
            Padding(
              key: ValueKey(block.id),
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
              child: Divider(color: colors.divider, thickness: 1.0),
            ),
          );
        }
      }
    }

    flushTextSegment();
    flushChecklistSegment();

    final blockIds = blocks.map((block) => block.id).toSet();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final removed = _segmentFocusNodes.keys.where((id) => !blockIds.contains(id)).toList();
      for (final id in removed) {
        if (!widget.controller.document.blocks.any((block) => block.id == id)) {
          _segmentFocusNodes.remove(id)?.dispose();
        }
      }
    });

    final column = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: segments,
    );
    return Listener(
      onPointerDown: _startDrag,
      onPointerMove: _updateDrag,
      onPointerUp: _endDrag,
      onPointerCancel: _endDrag,
      child: CustomPaint(
        key: _selectionPaintKey,
        foregroundPainter: _DocumentRangePainter(
          controller: widget.controller,
          fields: _fields,
          fieldsByBlock: _fieldsByBlock,
          paintKey: _selectionPaintKey,
          selectionColor: DefaultSelectionStyle.of(context).selectionColor ??
              colors.accent.withValues(alpha: 0.28),
          searchMatches: widget.searchMatches,
          activeSearchIndex: widget.activeSearchIndex,
          matchColor: colors.searchHighlight.withValues(alpha: 0.38),
          activeMatchColor: colors.searchHighlightActive.withValues(alpha: 0.55),
        ),
        child: TextSelectionTheme(
          data: TextSelectionTheme.of(context).copyWith(
            selectionColor: widget.controller.hasDocumentSelection
                ? Colors.transparent
                : null,
          ),
          child: column,
        ),
      ),
    );
  }
}

class _DocumentRangePainter extends CustomPainter {
  _DocumentRangePainter({
    required this.controller,
    required this.fields,
    required this.fieldsByBlock,
    required this.paintKey,
    required this.selectionColor,
    required this.searchMatches,
    required this.activeSearchIndex,
    required this.matchColor,
    required this.activeMatchColor,
  }) : super(repaint: controller);

  final RichDocumentController controller;
  final Map<FocusNode, RichEditorTextTarget> fields;
  final Map<int, RichEditorTextTarget> fieldsByBlock;
  final GlobalKey paintKey;
  final Color selectionColor;
  final List<TextRange> searchMatches;
  final int activeSearchIndex;
  final Color matchColor;
  final Color activeMatchColor;

  @override
  void paint(Canvas canvas, Size size) {
    final selection = controller.selection;
    if (!selection.isDocumentWide && searchMatches.isEmpty) return;
    final root = paintKey.currentContext?.findRenderObject();
    if (root == null) return;
    if (searchMatches.isNotEmpty) _paintSearchMatches(canvas, root);
    if (!selection.isDocumentWide) return;
    final start = selection.start;
    final end = selection.end;
    final paint = Paint()..color = selectionColor;
    for (final target in fields.values) {
      if (target.lastBlock < start.blockIndex || target.firstBlock > end.blockIndex) continue;
      _paintRange(canvas, root, target, target.toField(start) ?? 0, target.toField(end), paint);
    }
  }

  void _paintSearchMatches(Canvas canvas, RenderObject root) {
    final blocks = controller.document.blocks;
    final paint = Paint();
    var blockStart = 0;
    var matchIndex = 0;
    for (var index = 0; index < blocks.length && matchIndex < searchMatches.length; index++) {
      final block = blocks[index];
      final blockEnd = blockStart + block.plainText.length;
      final field = fieldsByBlock[index];
      while (matchIndex < searchMatches.length && searchMatches[matchIndex].start <= blockEnd) {
        final match = searchMatches[matchIndex];
        if (field != null && match.end <= blockEnd) {
          final offset = field.toField(RichDocumentPosition(
            blockIndex: index,
            blockId: block.id,
            offset: match.start - blockStart,
          ));
          if (offset != null) {
            paint.color = matchIndex == activeSearchIndex ? activeMatchColor : matchColor;
            _paintRange(canvas, root, field, offset, offset + match.end - match.start, paint);
          }
        }
        matchIndex++;
      }
      blockStart = blockEnd + 1;
    }
  }

  void _paintRange(Canvas canvas, RenderObject root, RichEditorTextTarget target,
      int start, int? end, Paint paint) {
    final editable = target.editable;
    if (editable == null || !editable.hasSize) return;
    final length = editable.text?.toPlainText().length ?? 0;
    final from = start.clamp(0, length);
    final to = (end ?? length).clamp(from, length);
    final boxes = editable.getBoxesForSelection(
      TextSelection(baseOffset: from, extentOffset: to),
    );
    final transform = editable.getTransformTo(root);
    for (final box in boxes) {
      canvas.drawRect(MatrixUtils.transformRect(transform, box.toRect()), paint);
    }
  }

  @override
  bool shouldRepaint(_DocumentRangePainter oldDelegate) => true;
}
