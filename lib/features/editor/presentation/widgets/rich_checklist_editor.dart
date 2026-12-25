import '../../../tasks/presentation/task_date_picker.dart';
import '../../../tasks/presentation/task_edit_sheet.dart';
import '../../../tasks/presentation/task_row_parts.dart';
import '../../../tasks/domain/task_document.dart' show StaleTask;
import '../../domain/task_metadata.dart';
import 'package:uuid/uuid.dart';
import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../../app/theme/app_typography.dart';
import '../../../../features/tags/domain/phosphor_icons.dart';
import '../../application/rich_document_controller.dart';
import '../../domain/document_selection.dart';
import '../../domain/markdown_styles.dart';
import '../../domain/rich_block.dart';
import '../../domain/rich_document.dart';
import '../../domain/rich_inline.dart';
import '../../domain/text_attributes.dart';
import 'rich_editor_text_target.dart';

/// Dedicated visual editor widget for checklist task items in Quiet Paper's Visual mode.
///
/// Each checklist item is rendered as a clean, baseline-aligned row with a clickable
/// Phosphor checkbox icon on the left and a dedicated [TextField] on the right.
///
/// Architectural invariants:
/// - The caret is physically inside the [TextField], entirely separate from the checkbox icon.
/// - Never uses `\uFFFC` placeholder characters or inline `WidgetSpan` hacks.
/// - Pressing Enter at the end of an item creates a new checklist item with a checkbox and focuses it.
/// - Pressing Enter on an empty checklist item exits checklist mode to a standard paragraph.
/// - Pressing Backspace at offset 0 of an empty item deletes it or exits to a paragraph.
class RichChecklistEditor extends StatefulWidget {
  const RichChecklistEditor({
    super.key,
    required this.controller,
    required this.blockIndices,
    this.focusNode,
    this.readOnly = false,
    this.onActiveTargetChanged,
    this.onChanged,
    this.onKeyEvent,
    this.onPaste,
    this.onTextTarget,
  });

  final RichDocumentController controller;
  final List<int> blockIndices;
  final FocusNode? focusNode;
  final bool readOnly;
  final void Function(TextEditingController controller, FocusNode focusNode)? onActiveTargetChanged;
  final ValueChanged<String>? onChanged;
  final FocusOnKeyEventCallback? onKeyEvent;
  final VoidCallback? onPaste;
  final ValueChanged<RichEditorTextTarget>? onTextTarget;

  @override
  State<RichChecklistEditor> createState() => _RichChecklistEditorState();
}

class _RichChecklistEditorState extends State<RichChecklistEditor> {
  final Map<String, _ChecklistItemTextController> _controllers = {};
  final Map<String, FocusNode> _focusNodes = {};
  final Map<String, VoidCallback> _focusListeners = {};
  final Set<FocusNode> _ownedFocusNodes = {};
  bool _isInternalUpdate = false;
  bool _isReconcilingStructure = false;
  RichDocumentSelection? _lastFocusSelection;
  RichDocument? _lastSyncedDocument;

  @override
  void initState() {
    super.initState();
    _syncItems();
    widget.controller.addListener(_onDocumentControllerChanged);
    _checkSelectionFocus();
  }

  @override
  void didUpdateWidget(RichChecklistEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onDocumentControllerChanged);
      widget.controller.addListener(_onDocumentControllerChanged);
    }
    _syncItems(rebuildSpans: false);
    _checkSelectionFocus();
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onDocumentControllerChanged);
    for (final entry in _focusNodes.entries) {
      entry.value.removeListener(_focusListeners[entry.key]!);
      if (_ownedFocusNodes.remove(entry.value)) entry.value.dispose();
    }
    for (final ctrl in _controllers.values) {
      ctrl.dispose();
    }
    _focusNodes.clear();
    _controllers.clear();
    super.dispose();
  }

  void _syncItems({bool rebuildSpans = true}) {
    _isInternalUpdate = true;
    try {
      final doc = widget.controller.document;
      _lastSyncedDocument = doc;
      final currentBlockIds = <String>{};

      for (final idx in widget.blockIndices) {
        if (idx >= doc.blocks.length) continue;
        final block = doc.blocks[idx];
        if (block is! ChecklistItemBlock) continue;
        currentBlockIds.add(block.id);

        if (!_controllers.containsKey(block.id)) {
          final ctrl = _ChecklistItemTextController(
            block: block,
            stylesGetter: () => widget.controller.styles,
          );
          ctrl.addListener(() => _onTextChanged(ctrl.block.id, ctrl));
          _controllers[block.id] = ctrl;
          if (widget.controller.selection.base.blockId == block.id) {
            _lastFocusSelection = null;
          }
        } else {
          final ctrl = _controllers[block.id]!;
          final blockChanged = ctrl.block != block;
          ctrl.block = block;
          if (ctrl.text != block.plainText) {
            final sel = ctrl.selection;
            ctrl.value = TextEditingValue(
              text: block.plainText,
              selection: TextSelection(
                baseOffset: sel.baseOffset.clamp(0, block.plainText.length),
                extentOffset: sel.extentOffset.clamp(0, block.plainText.length),
              ),
            );
          } else if (rebuildSpans && blockChanged) {
            ctrl.markNeedsRebuild();
          }
        }

        final externalNode = idx == 0 && !_focusNodes.values.contains(widget.focusNode) ? widget.focusNode : null;
        final existingNode = _focusNodes[block.id];
        if (existingNode == null) {
          final ctrl = _controllers[block.id]!;
          final node = externalNode ?? FocusNode();
          if (externalNode == null) _ownedFocusNodes.add(node);
          void onFocus() => _onFocusChanged(block.id, ctrl, node);
          _focusListeners[block.id] = onFocus;
          node.addListener(onFocus);
          _focusNodes[block.id] = node;
          if (widget.controller.selection.base.blockId == block.id) {
            _lastFocusSelection = null;
          }
        }
      }

      // Clean up removed blocks
      final removedIds = _controllers.keys.where((id) => !currentBlockIds.contains(id)).toList();
      for (final id in removedIds) {
        final node = _focusNodes[id];
        node?.removeListener(_focusListeners.remove(id)!);
        if (node != null && _ownedFocusNodes.remove(node)) node.dispose();
        _focusNodes.remove(id);
        _controllers[id]?.dispose();
        _controllers.remove(id);
      }
    } finally {
      _isInternalUpdate = false;
    }
  }

  void _onDocumentControllerChanged() {
    if (_isInternalUpdate) return;
    if (!mounted) return;

    // The parent rebuild supplies current indices after structural edits.
    // Reading the old indices here can dispose or update the wrong item.
    final doc = widget.controller.document;
    if (identical(doc, _lastSyncedDocument)) {
      _checkSelectionFocus();
      return;
    }
    final ids = widget.blockIndices
        .where((index) => index < doc.blocks.length && doc.blocks[index] is ChecklistItemBlock)
        .map((index) => doc.blocks[index].id)
        .toSet();
    if (!setEquals(ids, _controllers.keys.toSet())) {
      _isReconcilingStructure = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _isReconcilingStructure = false;
      });
      return;
    }
    _syncItems();

    _checkSelectionFocus();
  }

  void _checkSelectionFocus() {
    if (_isInternalUpdate || widget.controller.hasDocumentSelection) return;
    final sel = widget.controller.selection;
    if (sel == _lastFocusSelection) return;
    _lastFocusSelection = sel;
    final doc = widget.controller.document;
    final blockIdx = sel.base.blockIndex;
    if (widget.blockIndices.contains(blockIdx) && blockIdx < doc.blocks.length) {
      final block = doc.blocks[blockIdx];
      final fn = _focusNodes[block.id];
      final ctrl = _controllers[block.id];
      if (fn != null && ctrl != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || widget.readOnly ||
              widget.controller.selection != sel ||
              _focusNodes[block.id] != fn) {
            return;
          }
          final selection = TextSelection(
            baseOffset: sel.base.offset.clamp(0, ctrl.text.length),
            extentOffset: sel.extent.offset.clamp(0, ctrl.text.length),
            affinity: sel.affinity,
          );
          // Apply before focus listeners publish the previous local caret.
          _isInternalUpdate = true;
          try {
            if (ctrl.selection != selection) ctrl.selection = selection;
            if (!fn.hasFocus) fn.requestFocus();
          } finally {
            _isInternalUpdate = false;
          }
          widget.onActiveTargetChanged?.call(ctrl, fn);
        });
      }
    }
  }

  void _onFocusChanged(String blockId, _ChecklistItemTextController ctrl, FocusNode fn) {
    if (fn.hasFocus && !_isInternalUpdate && !_isReconcilingStructure) {
      final blockIndex = widget.controller.document.blocks.indexWhere((b) => b.id == blockId);
      if (blockIndex < 0) return;
      final offset = ctrl.selection.isValid ? ctrl.selection.baseOffset : ctrl.text.length;
      final currentSel = widget.controller.selection;
      if (!widget.controller.hasDocumentSelection &&
          (currentSel.base.blockIndex != blockIndex ||
          currentSel.base.blockId != blockId ||
          currentSel.base.offset != offset ||
          !currentSel.isCollapsed)) {
        _isInternalUpdate = true;
        try {
          widget.controller.updateSelection(
            RichDocumentSelection.collapsed(
              RichDocumentPosition(
                blockIndex: blockIndex,
                blockId: blockId,
                offset: offset,
              ),
            ),
          );
        } finally {
          _isInternalUpdate = false;
        }
      }
      widget.onActiveTargetChanged?.call(ctrl, fn);
    }
  }

  void _onTextChanged(String blockId, _ChecklistItemTextController ctrl) {
    if (_isInternalUpdate) return;
    final fn = _focusNodes[blockId];
    if (fn == null) return;

    // Linux can queue an editing value against the buffer from before a split.
    // Rebase that value onto the destination rather than inserting the old row again.
    final prefix = ctrl.consumedNativePrefix;
    if (prefix != null) {
      if (ctrl.text.startsWith(prefix) && ctrl.selection.isValid && ctrl.selection.start >= prefix.length) {
        _isInternalUpdate = true;
        try {
          ctrl.value = ctrl.value.copyWith(text: ctrl.text.substring(prefix.length),
            selection: TextSelection(baseOffset: ctrl.selection.baseOffset - prefix.length,
              extentOffset: ctrl.selection.extentOffset - prefix.length),
            composing: TextRange.empty);
        } finally {
          _isInternalUpdate = false;
        }
      } else {
        ctrl.consumedNativePrefix = null;
      }
    }
    final doc = widget.controller.document;
    final blockIndex = doc.blocks.indexWhere((b) => b.id == blockId);
    if (blockIndex < 0) return;
    final block = doc.blocks[blockIndex];
    if (!block.isTextBlock) return;

    final newText = ctrl.text;
    final textChanged = newText != block.plainText;
    if (!fn.hasFocus && !textChanged) return;
    if (textChanged) {
      _isInternalUpdate = true;
      try {
        final updatedSpans = _spliceSpans(
          spans: block.spans,
          oldText: block.plainText,
          newText: newText,
          defaultAttributes: widget.controller.typingAttributes,
        );
        if (newText.contains('\n') && ctrl.value.composing.isCollapsed) {
          widget.controller.updateChecklistInput(blockIndex, updatedSpans,
            caretOffset: ctrl.selection.isValid ? ctrl.selection.extentOffset : newText.length);
          _moveInputClient(blockId, ctrl, rebaseNativeUpdates: !kIsWeb && defaultTargetPlatform == TargetPlatform.linux);
          widget.onChanged?.call(widget.controller.toMarkdown());
          return;
        }
        widget.controller.updateBlockSpans(blockIndex, updatedSpans);
        final updated = widget.controller.document.blocks[blockIndex];
        if (updated is ChecklistItemBlock) ctrl.block = updated;
        widget.onChanged?.call(widget.controller.toMarkdown());
      } finally {
        _isInternalUpdate = false;
      }
    }

    final sel = ctrl.selection;
    if (sel.isValid && !widget.controller.hasDocumentSelection) {
      final currentSel = widget.controller.selection;
      final newBaseOffset = sel.baseOffset.clamp(0, newText.length);
      final newExtentOffset = sel.extentOffset.clamp(0, newText.length);
      if (currentSel.base.blockIndex != blockIndex ||
          currentSel.base.offset != newBaseOffset ||
          currentSel.extent.offset != newExtentOffset) {
        _isInternalUpdate = true;
        try {
          widget.controller.updateSelection(
            RichDocumentSelection(
              base: RichDocumentPosition(
                blockIndex: blockIndex,
                blockId: blockId,
                offset: newBaseOffset,
              ),
              extent: RichDocumentPosition(
                blockIndex: blockIndex,
                blockId: blockId,
                offset: newExtentOffset,
              ),
              affinity: sel.affinity,
            ),
          );
        } finally {
          _isInternalUpdate = false;
        }
      }
    }
  }

  Future<void> _editDate(String blockId) async {
    if (widget.readOnly) return;
    final block = widget.controller.document.findBlockById(blockId);
    if (block is! ChecklistItemBlock) return;
    if (block.taskData != null && block.taskMetadata == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Unsupported task metadata. Repair it in Source mode before changing the date.',
          ),
        ),
      );
      return;
    }
    final picked = await showTaskDatePicker(
      context,
      today: TaskDate.local(DateTime.now()),
      current: block.taskMetadata?.due,
    );
    if (picked == null || !mounted) return;
    final live = widget.controller.document.findBlockById(blockId);
    if (live is! ChecklistItemBlock ||
        live.taskMetadata?.due != block.taskMetadata?.due ||
        (live.taskData != null && live.taskMetadata == null)) {
      return;
    }
    if (picked.value != live.taskMetadata?.due) {
      final metadata = live.taskMetadata ?? TaskMetadata(id: const Uuid().v4());
      _updateTaskMetadata(live, metadata.withDate(picked.value));
    }
  }

  Future<void> _editDescription(ChecklistItemBlock block) async {
    if (widget.readOnly) return;
    await showTaskDescriptionEdit(
      context,
      description: block.taskMetadata?.description,
      onSave: (description) async {
        if (!mounted || widget.readOnly) throw const StaleTask();
        final live = widget.controller.document.findBlockById(block.id);
        if (live is! ChecklistItemBlock ||
            live.taskMetadata?.description != block.taskMetadata?.description) {
          throw const StaleTask();
        }
        if (live.taskData != null && live.taskMetadata == null) {
          throw const StaleTask(
            'Repair unsupported task metadata in Source mode.',
          );
        }
        if (description == live.taskMetadata?.description) return;
        final metadata =
            live.taskMetadata ?? TaskMetadata(id: const Uuid().v4());
        _updateTaskMetadata(live, metadata.withDescription(description));
      },
    );
  }

  void _updateTaskMetadata(ChecklistItemBlock block, TaskMetadata metadata) {
    final document = widget.controller.document;
    final blocks = [...document.blocks];
    blocks[document.findBlockIndexById(block.id)] = block.copyWith(
      taskData: metadata.toJson(),
    );
    widget.controller.setDocument(document.copyWith(blocks: blocks));
    widget.onChanged?.call(widget.controller.toMarkdown());
  }

  void _toggleChecked(int blockIndex) {
    if (widget.readOnly) return;
    widget.controller.toggleChecklistItemChecked(blockIndex);
    widget.onChanged?.call(widget.controller.toMarkdown());
  }

  void _moveInputClient(String sourceId, _ChecklistItemTextController ctrl, {bool rebaseNativeUpdates = false}) {
    final selection = widget.controller.selection;
    final target = widget.controller.document.blocks[selection.base.blockIndex];
    if (target.id == sourceId || target is! ChecklistItemBlock) return;
    // Reparent the mounted TextField along with its controller and FocusNode.
    // Native key events continue through the same IME client across the split.
    final displacedController = _controllers.remove(target.id);
    final displacedNode = _focusNodes.remove(target.id);
    if (displacedNode != null) displacedNode.removeListener(_focusListeners.remove(target.id)!);
    final node = _focusNodes.remove(sourceId)!;
    node.removeListener(_focusListeners.remove(sourceId)!);
    _controllers.remove(sourceId);
    _controllers[target.id] = ctrl;
    _focusNodes[target.id] = node;
    void onFocus() => _onFocusChanged(target.id, ctrl, node);
    _focusListeners[target.id] = onFocus;
    node.addListener(onFocus);
    final wasInternalUpdate = _isInternalUpdate;
    _isInternalUpdate = true;
    try {
      // Navigation exchanges the inactive target field with the active client,
      // keeping focus usable even if another key arrives before the next frame.
      if (displacedController != null && displacedNode != null) {
        final source = widget.controller.document.blocks.firstWhere((b) => b.id == sourceId) as ChecklistItemBlock;
        displacedController.block = source;
        displacedController.value = TextEditingValue(text: source.plainText,
          selection: TextSelection.collapsed(offset: source.plainText.length));
        _controllers[sourceId] = displacedController;
        _focusNodes[sourceId] = displacedNode;
        void onSourceFocus() => _onFocusChanged(sourceId, displacedController, displacedNode);
        _focusListeners[sourceId] = onSourceFocus;
        displacedNode.addListener(onSourceFocus);
      }
      if (rebaseNativeUpdates) {
        final consumedLength = (ctrl.text.length - target.plainText.length).clamp(0, ctrl.text.length);
        ctrl.consumedNativePrefix = (ctrl.consumedNativePrefix ?? '') + ctrl.text.substring(0, consumedLength);
      }
      ctrl.block = target;
      ctrl.value = TextEditingValue(text: target.plainText,
        selection: TextSelection.collapsed(offset: selection.base.offset));
    } finally {
      _isInternalUpdate = wasInternalUpdate;
    }
  }

  KeyEventResult _handleEnter(int blockIndex, ChecklistItemBlock block, _ChecklistItemTextController ctrl, {required String sourceId}) {
    if (widget.readOnly) return KeyEventResult.ignored;
    if (ctrl.value.composing.isValid && !ctrl.value.composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    // Linux delivers printable keys through the IME after the framework key
    // response. Handling Enter here can overtake an earlier character update.
    // Let the ordered IME newline perform the split instead.
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.linux) {
      return KeyEventResult.ignored;
    }
    final sel = ctrl.selection;
    final cursorOffset = sel.isValid ? sel.start.clamp(0, block.plainText.length) : block.plainText.length;
    widget.controller.handleEnterAt(RichDocumentPosition(
      blockIndex: blockIndex, blockId: block.id,
      offset: block.plainText.trim().isEmpty ? 0 : cursorOffset,
    ), replacementEnd: sel.isValid ? sel.end : cursorOffset);
    _moveInputClient(sourceId, ctrl);
    widget.onChanged?.call(widget.controller.toMarkdown());
    return KeyEventResult.handled;
  }

  KeyEventResult _handleBackspace(int blockIndex, int itemPosition, ChecklistItemBlock block, _ChecklistItemTextController ctrl) {
    if (widget.readOnly) return KeyEventResult.ignored;
    final sel = ctrl.selection;
    if (!sel.isValid || !sel.isCollapsed || sel.baseOffset != 0) {
      return KeyEventResult.ignored;
    }

    // At offset 0 of an empty item:
    if (block.plainText.isEmpty) {
      // If there is a preceding block, delete this empty item and focus preceding block
      if (blockIndex > 0) {
        final prevBlock = widget.controller.document.blocks[blockIndex - 1];
        final prevLength = prevBlock.plainText.length;
        final newBlocks = List<RichBlock>.from(widget.controller.document.blocks);
        newBlocks.removeAt(blockIndex);
        widget.controller.setDocument(
          widget.controller.document.copyWith(blocks: newBlocks),
          newSelection: RichDocumentSelection.collapsed(RichDocumentPosition(
            blockIndex: blockIndex - 1,
            blockId: prevBlock.id,
            offset: prevLength,
          )),
        );
        widget.onChanged?.call(widget.controller.toMarkdown());
        return KeyEventResult.handled;
      }

      // If it's the very first block, convert to paragraph
      widget.controller.handleBackspaceAtStart();
      widget.onChanged?.call(widget.controller.toMarkdown());
      return KeyEventResult.handled;
    }

    // At offset 0 of a non-empty item:
    // If there is a preceding checklist item, merge this item's text into it
    if (itemPosition > 0) {
      final prevBlockIdx = widget.blockIndices[itemPosition - 1];
      final prevBlock = widget.controller.document.blocks[prevBlockIdx];
      if (prevBlock is ChecklistItemBlock) {
        final prevLength = prevBlock.plainText.length;
        final mergedSpans = [...prevBlock.spans, ...block.spans].normalized();
        final updatedPrev = prevBlock.copyWith(spans: mergedSpans);
        final newBlocks = List<RichBlock>.from(widget.controller.document.blocks);
        newBlocks[prevBlockIdx] = updatedPrev;
        newBlocks.removeAt(blockIndex);
        widget.controller.setDocument(
          widget.controller.document.copyWith(blocks: newBlocks),
          newSelection: RichDocumentSelection.collapsed(RichDocumentPosition(
            blockIndex: prevBlockIdx,
            blockId: prevBlock.id,
            offset: prevLength,
          )),
        );
        widget.onChanged?.call(widget.controller.toMarkdown());
        return KeyEventResult.handled;
      }
    }

    // Otherwise, convert item to paragraph
    widget.controller.handleBackspaceAtStart();
    widget.onChanged?.call(widget.controller.toMarkdown());
    return KeyEventResult.handled;
  }

  KeyEventResult _handleDelete(int blockIndex, ChecklistItemBlock block, _ChecklistItemTextController ctrl) {
    if (widget.readOnly || !ctrl.selection.isValid ||
        !ctrl.selection.isCollapsed || ctrl.selection.extentOffset != ctrl.text.length) {
      return KeyEventResult.ignored;
    }
    final doc = widget.controller.document;
    if (blockIndex + 1 >= doc.blocks.length) return KeyEventResult.ignored;
    final next = doc.blocks[blockIndex + 1];
    if (next is! ChecklistItemBlock) return KeyEventResult.ignored;
    if (next.taskMetadata?.due != null || next.taskMetadata?.description != null) {
      _confirmTaskJoin(block, next, ctrl.text.length);
      return KeyEventResult.handled;
    }
    final blocks = List<RichBlock>.from(doc.blocks);
    blocks[blockIndex] = block.copyWith(spans: [...block.spans, ...next.spans].normalized());
    blocks.removeAt(blockIndex + 1);
    widget.controller.setDocument(doc.copyWith(blocks: blocks),
      newSelection: RichDocumentSelection.collapsed(RichDocumentPosition(
        blockIndex: blockIndex, blockId: block.id, offset: ctrl.text.length,
      )),
    );
    widget.onChanged?.call(widget.controller.toMarkdown());
    return KeyEventResult.handled;
  }

  bool _joining = false;
  Future<void> _confirmTaskJoin(
    ChecklistItemBlock first,
    ChecklistItemBlock second,
    int offset,
  ) async {
    if (_joining) return;
    _joining = true;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Join tasks?'),
        content: Text(
          second.taskMetadata?.description == null
              ? 'The first task keeps its date. The second task’s date will be removed.'
              : 'The first task keeps its details. Joining removes the second task’s description and any due date.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Join'),
          ),
        ],
      ),
    );
    _joining = false;
    if (confirmed != true || !mounted) return;
    final document = widget.controller.document;
    final index = document.findBlockIndexById(first.id);
    if (index < 0 ||
        index + 1 >= document.blocks.length ||
        document.blocks[index] != first ||
        document.blocks[index + 1] != second) {
      return;
    }
    final blocks = [...document.blocks];
    blocks[index] = first.copyWith(
      spans: [...first.spans, ...second.spans].normalized(),
    );
    blocks.removeAt(index + 1);
    widget.controller.setDocument(
      document.copyWith(blocks: blocks),
      newSelection: RichDocumentSelection.collapsed(
        RichDocumentPosition(
          blockIndex: index,
          blockId: first.id,
          offset: offset,
        ),
      ),
    );
    widget.onChanged?.call(widget.controller.toMarkdown());
  }

  bool _atVerticalBoundary(int position, {required bool up}) {
    final block = widget.controller.document.blocks[widget.blockIndices[position]];
    final ctrl = _controllers[block.id]!;
    if (!ctrl.selection.isValid || !ctrl.selection.isCollapsed) return false;
    final state = _focusNodes[block.id]?.context?.findAncestorStateOfType<EditableTextState>();
    if (state == null) return ctrl.selection.extentOffset == (up ? 0 : ctrl.text.length);
    final render = state.renderEditable;
    final caret = render.getLocalRectForCaret(TextPosition(offset: ctrl.selection.extentOffset));
    final boundary = render.getLocalRectForCaret(TextPosition(offset: up ? 0 : ctrl.text.length));
    return (caret.top - boundary.top).abs() < 0.5;
  }

  KeyEventResult _moveVertically(int position, {required bool up}) {
    if (!_atVerticalBoundary(position, up: up)) return KeyEventResult.ignored;
    final target = position + (up ? -1 : 1);
    if (target < 0 || target >= widget.blockIndices.length) return KeyEventResult.ignored;
    final doc = widget.controller.document;
    final currentId = doc.blocks[widget.blockIndices[position]].id;
    final targetId = doc.blocks[widget.blockIndices[target]].id;
    final ctrl = _controllers[targetId]!;
    final node = _focusNodes[targetId]!;
    final currentState = _focusNodes[currentId]?.context?.findAncestorStateOfType<EditableTextState>();
    final targetState = node.context?.findAncestorStateOfType<EditableTextState>();
    var offset = up ? ctrl.text.length : 0;
    if (currentState != null && targetState != null) {
      final currentRender = currentState.renderEditable;
      final targetRender = targetState.renderEditable;
      final caret = currentRender.getLocalRectForCaret(
        TextPosition(offset: _controllers[currentId]!.selection.extentOffset),
      );
      final boundary = targetRender.getLocalRectForCaret(TextPosition(offset: offset));
      final x = currentRender.localToGlobal(caret.center).dx;
      final y = targetRender.localToGlobal(boundary.center).dy;
      offset = targetRender.getPositionForPoint(Offset(x, y)).offset.clamp(0, ctrl.text.length);
    }
    // Publish the destination before the asynchronous focus notification can
    // reconcile an older row selection over this navigation request.
    _isInternalUpdate = true;
    try {
      ctrl.selection = TextSelection.collapsed(offset: offset);
      widget.controller.updateSelection(RichDocumentSelection.collapsed(
        RichDocumentPosition(blockIndex: widget.blockIndices[target], blockId: targetId, offset: offset),
      ));
      _moveInputClient(currentId, _controllers[currentId]!);
    } finally {
      _isInternalUpdate = false;
    }
    setState(() {});
    widget.onActiveTargetChanged?.call(_controllers[targetId]!, _focusNodes[targetId]!);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final styles =
        widget.controller.styles ?? MarkdownStyles.fromColors(colors);
    final doc = widget.controller.document;

    final children = <Widget>[];

    for (var i = 0; i < widget.blockIndices.length; i++) {
      final blockIdx = widget.blockIndices[i];
      if (blockIdx >= doc.blocks.length) continue;
      final block = doc.blocks[blockIdx];
      if (block is! ChecklistItemBlock) continue;

      final ctrl = _controllers[block.id];
      final fn = _focusNodes[block.id];
      if (ctrl == null || fn == null) continue;
      widget.onTextTarget?.call(
        RichEditorTextTarget.single(
          focusNode: fn,
          blockIndex: blockIdx,
          blockId: block.id,
        ),
      );

      final isChecked = block.isChecked;

      children.add(
        Container(
          key: ValueKey(block.id),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: colors.divider)),
          ),
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Focus(
            onKeyEvent: (node, event) {
              if (!fn.hasFocus) return KeyEventResult.ignored;
              final result =
                  widget.onKeyEvent?.call(node, event) ??
                  KeyEventResult.ignored;
              if (result != KeyEventResult.ignored) return result;
              if (event is KeyDownEvent || event is KeyRepeatEvent) {
                final liveId = ctrl.block.id;
                final liveIndex = widget.controller.document.blocks.indexWhere(
                  (b) => b.id == liveId,
                );
                if (liveIndex < 0) return KeyEventResult.ignored;
                final liveBlock = widget.controller.document.blocks[liveIndex];
                if (liveBlock is! ChecklistItemBlock) {
                  return KeyEventResult.ignored;
                }
                if ((event.logicalKey == LogicalKeyboardKey.enter ||
                    event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
                  return _handleEnter(
                    liveIndex,
                    liveBlock,
                    ctrl,
                    sourceId: liveId,
                  );
                } else if (event.logicalKey == LogicalKeyboardKey.delete) {
                  return _handleDelete(liveIndex, liveBlock, ctrl);
                } else if (event.logicalKey == LogicalKeyboardKey.backspace) {
                  return _handleBackspace(
                    liveIndex,
                    widget.blockIndices.indexOf(liveIndex),
                    liveBlock,
                    ctrl,
                  );
                } else if (!HardwareKeyboard.instance.isShiftPressed &&
                    !HardwareKeyboard.instance.isControlPressed &&
                    !HardwareKeyboard.instance.isMetaPressed &&
                    !HardwareKeyboard.instance.isAltPressed) {
                  if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
                    return _moveVertically(
                      widget.blockIndices.indexOf(liveIndex),
                      up: true,
                    );
                  } else if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
                    return _moveVertically(
                      widget.blockIndices.indexOf(liveIndex),
                      up: false,
                    );
                  }
                }
              }
              return KeyEventResult.ignored;
            },
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.keyB, control: true):
                    widget.controller.toggleBold,
                const SingleActivator(LogicalKeyboardKey.keyB, meta: true):
                    widget.controller.toggleBold,
                const SingleActivator(LogicalKeyboardKey.keyI, control: true):
                    widget.controller.toggleItalic,
                const SingleActivator(LogicalKeyboardKey.keyI, meta: true):
                    widget.controller.toggleItalic,
                const SingleActivator(
                  LogicalKeyboardKey.keyX,
                  control: true,
                  shift: true,
                ): widget.controller.toggleStrike,
                const SingleActivator(
                  LogicalKeyboardKey.keyX,
                  meta: true,
                  shift: true,
                ): widget.controller.toggleStrike,
                const SingleActivator(
                  LogicalKeyboardKey.keyH,
                  control: true,
                  shift: true,
                ): widget.controller.toggleHighlight,
                const SingleActivator(
                  LogicalKeyboardKey.keyH,
                  meta: true,
                  shift: true,
                ): widget.controller.toggleHighlight,
                const SingleActivator(
                  LogicalKeyboardKey.keyC,
                  control: true,
                  shift: true,
                ): widget.controller.toggleChecklist,
                const SingleActivator(
                  LogicalKeyboardKey.keyC,
                  meta: true,
                  shift: true,
                ): widget.controller.toggleChecklist,
                const SingleActivator(LogicalKeyboardKey.keyZ, control: true):
                    widget.controller.undo,
                const SingleActivator(LogicalKeyboardKey.keyZ, meta: true):
                    widget.controller.undo,
                const SingleActivator(
                  LogicalKeyboardKey.keyZ,
                  control: true,
                  shift: true,
                ): widget.controller.redo,
                const SingleActivator(
                  LogicalKeyboardKey.keyZ,
                  meta: true,
                  shift: true,
                ): widget.controller.redo,
                const SingleActivator(LogicalKeyboardKey.keyY, control: true):
                    widget.controller.redo,
                const SingleActivator(LogicalKeyboardKey.keyY, meta: true):
                    widget.controller.redo,
                if (widget.onPaste != null) ...{
                  const SingleActivator(LogicalKeyboardKey.keyV, control: true):
                      widget.onPaste!,
                  const SingleActivator(LogicalKeyboardKey.keyV, meta: true):
                      widget.onPaste!,
                },
              },
              child: LayoutBuilder(
                builder: (context, constraints) => Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: math.min(
                        block.indent * 24,
                        constraints.maxWidth / 3,
                      ),
                    ),
                    TaskCheckbox(
                      completed: isChecked,
                      title: block.plainText,
                      onPressed: widget.readOnly
                          ? null
                          : () => _toggleChecked(blockIdx),
                    ),
                    const SizedBox(width: 4),
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            TextField(
                              key: ctrl.fieldKey,
                              inputFormatters: [
                                replaceRichDocumentSelection(widget.controller),
                              ],
                              controller: ctrl,
                              focusNode: fn,
                              readOnly: widget.readOnly,
                              maxLines: null,
                              keyboardType: TextInputType.multiline,
                              cursorColor: colors.accent,
                              contextMenuBuilder: (context, editableTextState) {
                                final rawButtonItems =
                                    editableTextState.contextMenuButtonItems;
                                final buttonItems = rawButtonItems.map((item) {
                                  if (item.type ==
                                          ContextMenuButtonType.paste &&
                                      widget.onPaste != null) {
                                    return ContextMenuButtonItem(
                                      type: ContextMenuButtonType.paste,
                                      label: item.label,
                                      onPressed: () {
                                        ContextMenuController.removeAny();
                                        widget.onPaste!();
                                      },
                                    );
                                  }
                                  return item;
                                }).toList();
                                if (!widget.readOnly) {
                                  buttonItems.add(
                                    ContextMenuButtonItem(
                                      label: 'Due date',
                                      onPressed: () {
                                        ContextMenuController.removeAny();
                                        _editDate(block.id);
                                      },
                                    ),
                                  );
                                }
                                return AdaptiveTextSelectionToolbar.buttonItems(
                                  anchors: editableTextState.contextMenuAnchors,
                                  buttonItems: buttonItems,
                                );
                              },
                              style: taskTitleStyle(
                                context,
                                completed: isChecked,
                                fontSize: styles.body.fontSize,
                              ),
                              decoration: InputDecoration(
                                isDense: true,
                                contentPadding: EdgeInsets.zero,
                                border: InputBorder.none,
                                hintText:
                                    widget.blockIndices.length == 1 &&
                                        block.plainText.isEmpty
                                    ? 'To-do'
                                    : null,
                                hintStyle: taskTitleStyle(
                                  context,
                                  completed: false,
                                  fontSize: styles.body.fontSize,
                                ).copyWith(color: colors.textTertiary),
                              ),
                              onTap: () {
                                widget.onActiveTargetChanged?.call(ctrl, fn);
                              },
                            ),
                            TaskDescription(block.taskMetadata?.description),
                          ],
                        ),
                      ),
                    ),
                    if (!widget.readOnly)
                      TaskRowAction(
                        icon: PhosphorIconsRegular.pencilSimple,
                        tooltip: block.taskMetadata?.description == null
                            ? 'Add description'
                            : 'Edit description',
                        onPressed: () => _editDescription(block),
                      ),
                    if (!widget.readOnly || block.taskMetadata?.due != null)
                      TaskScheduleButton(
                        due: block.taskMetadata?.due,
                        onPressed: widget.readOnly
                            ? null
                            : () => _editDate(block.id),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: children,
    );
  }

  static List<RichInlineSpan> _spliceSpans({
    required List<RichInlineSpan> spans,
    required String oldText,
    required String newText,
    required TextAttributes defaultAttributes,
  }) {
    if (spans.isEmpty || oldText.isEmpty) {
      return [RichInlineSpan(text: newText, attributes: defaultAttributes)].normalized();
    }
    if (oldText == newText) return spans;

    var prefixLen = 0;
    final minLen = math.min(oldText.length, newText.length);
    while (prefixLen < minLen && oldText.codeUnitAt(prefixLen) == newText.codeUnitAt(prefixLen)) {
      prefixLen++;
    }

    var oldSuffixLen = 0;
    while (oldSuffixLen < oldText.length - prefixLen &&
        oldSuffixLen < newText.length - prefixLen &&
        oldText.codeUnitAt(oldText.length - 1 - oldSuffixLen) ==
            newText.codeUnitAt(newText.length - 1 - oldSuffixLen)) {
      oldSuffixLen++;
    }

    final deleteStart = prefixLen;
    final deleteEnd = oldText.length - oldSuffixLen;
    final inserted = newText.substring(prefixLen, newText.length - oldSuffixLen);

    final result = <RichInlineSpan>[];
    var insertedHandled = false;
    var currentOffset = 0;

    for (final span in spans) {
      final spanStart = currentOffset;
      final spanEnd = currentOffset + span.length;
      currentOffset = spanEnd;

      if (spanEnd <= deleteStart) {
        result.add(span);
        continue;
      }

      if (spanStart >= deleteEnd) {
        if (!insertedHandled && inserted.isNotEmpty) {
          result.add(RichInlineSpan(text: inserted, attributes: defaultAttributes));
          insertedHandled = true;
        }
        result.add(span);
        continue;
      }

      if (spanStart < deleteStart) {
        result.add(span.slice(0, deleteStart - spanStart));
      }

      if (!insertedHandled && inserted.isNotEmpty) {
        result.add(RichInlineSpan(text: inserted, attributes: defaultAttributes));
        insertedHandled = true;
      }

      if (spanEnd > deleteEnd) {
        result.add(span.slice(deleteEnd - spanStart));
      }
    }

    if (!insertedHandled && inserted.isNotEmpty) {
      result.add(RichInlineSpan(text: inserted, attributes: defaultAttributes));
    }

    return result.normalized();
  }
}

/// Custom [TextEditingController] rendering rich inline spans (bold, italic, code, links)
/// directly inside each checklist item.
class _ChecklistItemTextController extends TextEditingController {
  final fieldKey = GlobalKey();
  String? consumedNativePrefix;
  _ChecklistItemTextController({
    required this.block,
    required this.stylesGetter,
  }) : super(text: block.plainText);

  ChecklistItemBlock block;
  final MarkdownStyles? Function() stylesGetter;

  void markNeedsRebuild() {
    notifyListeners();
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final colors = context.appColors;
    final styles = stylesGetter() ?? MarkdownStyles.fromColors(colors);
    final baseStyle = taskTitleStyle(
      context,
      completed: block.isChecked,
      fontSize: styles.body.fontSize,
    );

    return TextSpan(
      style: style,
      children: _buildInlineSpans(block.spans, baseStyle, colors),
    );
  }

  List<InlineSpan> _buildInlineSpans(
    List<RichInlineSpan> spans,
    TextStyle baseStyle,
    AppColors colors,
  ) {
    if (spans.isEmpty) {
      return [TextSpan(text: '', style: baseStyle)];
    }

    final result = <InlineSpan>[];
    for (var i = 0; i < spans.length; i++) {
      final span = spans[i];
      var spanStyle = baseStyle;
      final attr = span.attributes;

      if (attr.isBold) {
        spanStyle = spanStyle.copyWith(fontWeight: FontWeight.bold);
      }
      if (attr.isItalic) {
        spanStyle = spanStyle.copyWith(fontStyle: FontStyle.italic);
      }
      final decorations = <TextDecoration>[];
      if (block.isChecked) {
        decorations.add(TextDecoration.lineThrough);
      } else if (attr.isStrike) {
        decorations.add(TextDecoration.lineThrough);
      }
      if (attr.hasLink) {
        decorations.add(TextDecoration.underline);
      }
      if (decorations.isNotEmpty) {
        spanStyle = spanStyle.copyWith(
          decoration: TextDecoration.combine(decorations),
        );
      }
      if (attr.isHighlight) {
        spanStyle = spanStyle.copyWith(
          backgroundColor: colors.accent.withValues(alpha: 0.22),
        );
      }
      if (attr.isCode) {
        spanStyle = spanStyle.copyWith(
          fontFamily: AppTypography.editorCode.fontFamily,
          backgroundColor: colors.surface,
          fontSize: (spanStyle.fontSize ?? 16.0) * 0.92,
        );
      }
      if (attr.hasLink) {
        spanStyle = spanStyle.copyWith(
          color: colors.accent,
        );
      }
      if (attr.hasTag) {
        spanStyle = spanStyle.copyWith(
          color: colors.accent,
          fontWeight: FontWeight.w600,
        );
      }

      result.add(TextSpan(text: span.text, style: spanStyle));
    }

    return result;
  }
}
