import '../../../tasks/presentation/task_text_field_actions.dart';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../../../app/theme/app_colors.dart';
import '../../../../app/theme/app_typography.dart';
import '../../application/markdown_editing_controller.dart';
import '../../application/markdown_formatter.dart';
import '../../application/markdown_table_controller.dart';
import '../../application/markdown_table_parser.dart';
import '../../application/markdown_text_input_formatter.dart';
import '../../domain/editor_editing_style.dart';
import '../../domain/markdown_table.dart';
import '../../domain/markdown_table_position.dart';
import '../../../../core/markdown/markdown_helper.dart';
import '../../../../core/syntax/presentation/language_selector_sheet.dart';
import '../../../../core/utils/debouncer.dart';
import '../../application/quiet_super_editor_controller.dart';
import '../../application/rich_document_controller.dart';
import '../../application/rich_document_serializer.dart';
import '../../domain/rich_document.dart';
import 'code_block_overlay.dart';
import 'heading/markdown_heading_action_sheet.dart';
import 'link_prompt_dialog.dart';
import 'quiet_super_editor.dart';
import 'rich_editor_surface.dart';
import 'table/markdown_table_editor.dart';
import 'table/markdown_table_view.dart';

/// A dedicated, distraction-free Markdown and Visual (WYSIWYG) editor widget.
///
/// In [EditorEditingStyle.wysiwyg], renders the rich visual document editor
/// where users edit real headings, checklists, lists, tables, and formatted runs without syntax noise.
/// In [EditorEditingStyle.markdown], renders the source-oriented Markdown editor.
class MarkdownEditor extends StatefulWidget {
  const MarkdownEditor({
    super.key,
    required this.controller,
    this.allowRemoteLinkPreviews = true,
    required this.focusNode,
    this.editingStyle = EditorEditingStyle.markdown,
    this.stripFrontmatter = false,
    this.hintText = 'Start writing...',
    this.textCapitalization = TextCapitalization.sentences,
    this.keyboardType = TextInputType.multiline,
    this.onChanged,
    this.scrollPadding = const EdgeInsets.all(20.0),
    this.readOnly = false,
    this.searchQuery,
    this.visualSearchMatches = const [],
    this.activeVisualSearchIndex = 0,
    this.onActiveTargetChanged,
    this.onNoteLinkPrompt,
    this.onRichControllerChanged,
    this.superController,
    this.noteId,
    this.onKeyEvent,
    this.onPaste,
    this.onCaretPositionChanged,
  });

  final MarkdownEditingController controller;
  final bool allowRemoteLinkPreviews;
  final FocusNode focusNode;
  final EditorEditingStyle editingStyle;
  final bool stripFrontmatter;
  final String hintText;
  final TextCapitalization textCapitalization;
  final TextInputType keyboardType;
  final ValueChanged<String>? onChanged;
  final EdgeInsets scrollPadding;
  final bool readOnly;
  final String? searchQuery;
  final List<TextRange> visualSearchMatches;
  final int activeVisualSearchIndex;
  final void Function(TextEditingController controller, FocusNode focusNode)? onActiveTargetChanged;
  final VoidCallback? onNoteLinkPrompt;
  final FocusOnKeyEventCallback? onKeyEvent;
  final VoidCallback? onPaste;

  /// Optional callback invoked when the active caret position changes (e.g., from SuperEditor).
  final ValueChanged<Offset>? onCaretPositionChanged;

  /// Called when the [RichDocumentController] is created or disposed.
  final ValueChanged<RichDocumentController?>? onRichControllerChanged;

  /// Optional controller bridging SuperEditor with formatting toolbar and shortcuts.
  final QuietSuperEditorController? superController;

  /// Current note identifier for asset and document resolution.
  final String? noteId;

  @override
  State<MarkdownEditor> createState() => MarkdownEditorState();
}

class MarkdownEditorState extends State<MarkdownEditor> {
  static const _tableParser = MarkdownTableParser();

  MarkdownTable? _activeTable;
  MarkdownTableController? _activeTableController;
  RichDocumentController? _richController;
  final _richSurfaceKey = GlobalKey<RichEditorSurfaceState>();
  final _sourceSegmentKeys = <int, GlobalKey<_TextSegmentFieldState>>{};
  final _sourceSegments = <({
    int start, int end, GlobalKey<_TextSegmentFieldState> key,
  })>[];
  int? _segmentedSourceCaret;
  final Debouncer _autosaveDebouncer = Debouncer(duration: const Duration(milliseconds: 50));
  bool _isSyncing = false;
  late String _lastSourceText;

  @override
  void initState() {
    super.initState();
    _lastSourceText = widget.controller.text;
    _initRichController();
    widget.controller.addListener(_onSourceControllerChanged);
  }

  bool _hasShownLargeDocumentToast = false;

  void _notifyLargeDocumentFallback(BuildContext context) {
    if (_hasShownLargeDocumentToast) return;
    _hasShownLargeDocumentToast = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Document too large for visual editing — using Markdown mode'),
          duration: Duration(seconds: 3),
          behavior: SnackBarBehavior.floating,
        ),
      );
    });
  }

  void _initRichController({int? initialMarkdownCaret}) {
    final isTooLarge = RichDocumentController.isDocumentTooLargeForWysiwyg(widget.controller.text);
    if (widget.editingStyle == EditorEditingStyle.wysiwyg && !isTooLarge) {
      _richController?.dispose();
      _richController = RichDocumentController(
        initialMarkdown: widget.controller.text,
        initialMarkdownCaret: initialMarkdownCaret,
        styles: widget.controller.styles,
        stripFrontmatter: widget.stripFrontmatter,
        onDocumentChanged: _onRichDocumentChanged,
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onRichControllerChanged?.call(_richController);
      });
    } else {
      widget.onRichControllerChanged?.call(null);
      _richController?.dispose();
      _richController = null;
    }
  }

  void focusAtSelection() {
    if (_richSurfaceKey.currentState?.focusAtSelection() ?? false) return;
    final caret = widget.controller.selection.extentOffset;
    final segment = _sourceSegments.where((segment) => caret <= segment.end).firstOrNull ??
        _sourceSegments.lastOrNull;
    final field = segment?.key.currentState;
    if (segment != null && field != null) {
      field.focusAtOffset(caret - segment.start);
      return;
    }
    widget.focusNode.requestFocus();
  }

  void _onRichDocumentChanged(RichDocument doc) {
    if (_isSyncing) return;
    _autosaveDebouncer.run(_flushRichContent);
  }

  /// Publish pending visual edits through the same canonical autosave path.
  void flushPendingChanges() => _flushRichContent();

  void _flushRichContent() {
    _autosaveDebouncer.cancel();
    if (_richController == null || _isSyncing || !_richController!.isDirty) return;
    final newContent = _richController!.hasFrontmatter
        ? _richController!.toMarkdown()
        : _richController!.toJsonString();
    if (widget.controller.text != newContent) {
      _isSyncing = true;
      try {
        _richController!.markClean();
        widget.controller.value = TextEditingValue(
          text: newContent,
          selection: widget.controller.selection,
        );
        widget.onChanged?.call(newContent);
      } finally {
        _isSyncing = false;
      }
    }
  }

  @override
  void didUpdateWidget(MarkdownEditor oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (oldWidget.controller != widget.controller) {
      _hasShownLargeDocumentToast = false;
    }

    if (oldWidget.editingStyle != widget.editingStyle ||
        oldWidget.stripFrontmatter != widget.stripFrontmatter) {
      if (oldWidget.editingStyle == EditorEditingStyle.wysiwyg &&
          widget.editingStyle != EditorEditingStyle.wysiwyg) {
        _segmentedSourceCaret = null;
        String? md;
        final richCaret = _richController?.markdownCaretOffset;
        if (RichDocument.isJson(widget.controller.text)) {
          if (_richController != null) {
            md = _richController!.toMarkdown();
          } else {
            try {
              final doc = RichDocument.fromJson(jsonDecode(widget.controller.text) as Map<String, dynamic>);
              md = const RichDocumentSerializer().serialize(doc);
            } catch (_) {}
          }
        }
        _initRichController();
        if (md != null && widget.controller.text != md) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            _isSyncing = true;
            try {
              widget.controller.value = TextEditingValue(
                text: md!,
                selection: TextSelection.collapsed(
                  offset: (richCaret ?? widget.controller.selection.extentOffset)
                      .clamp(0, md.length),
                ),
              );
              widget.onChanged?.call(md);
            } finally {
              _isSyncing = false;
            }
          });
        }
      } else if (oldWidget.editingStyle != EditorEditingStyle.wysiwyg &&
          widget.editingStyle == EditorEditingStyle.wysiwyg) {
        final caret = oldWidget.editingStyle == EditorEditingStyle.markdown
            ? _segmentedSourceCaret ?? widget.controller.selection.extentOffset
            : null;
        _initRichController(initialMarkdownCaret: caret);
        if (_richController != null && !_richController!.hasFrontmatter) {
          final jsonStr = _richController!.toJsonString();
          if (widget.controller.text != jsonStr) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              _isSyncing = true;
              try {
                final sel = widget.controller.selection;
                widget.controller.value = TextEditingValue(
                  text: jsonStr,
                  selection: TextSelection(
                    baseOffset: sel.baseOffset.clamp(0, jsonStr.length),
                    extentOffset: sel.extentOffset.clamp(0, jsonStr.length),
                  ),
                );
                widget.onChanged?.call(jsonStr);
              } finally {
                _isSyncing = false;
              }
            });
          }
        }
      } else {
        _initRichController();
      }
    }

    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onSourceControllerChanged);
      widget.controller.addListener(_onSourceControllerChanged);
      _lastSourceText = widget.controller.text;
      if (_richController != null) {
        _richController!.styles = widget.controller.styles;
        _richController!.setContent(widget.controller.text);
      }
      _syncActiveTableWithDocument();
    } else {
      if (_richController != null) {
        if (widget.controller.styles != _richController!.styles) {
          _richController!.styles = widget.controller.styles;
        }
      }
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onSourceControllerChanged);
    if (_autosaveDebouncer.isActive && _richController != null && _richController!.isDirty) {
      final flushedContent = _richController!.hasFrontmatter
          ? _richController!.toMarkdown()
          : _richController!.toJsonString();
      widget.onChanged?.call(flushedContent);
    }
    _autosaveDebouncer.cancel();
    _autosaveDebouncer.dispose();
    widget.onRichControllerChanged?.call(null);
    _richController?.dispose();
    _richController = null;
    _activeTableController?.removeListener(_onActiveTableChanged);
    _activeTableController?.dispose();
    _activeTableController = null;
    _activeTable = null;
    super.dispose();
  }

  void _onSourceControllerChanged() {
    final text = widget.controller.text;
    final contentChanged = text != _lastSourceText;
    _lastSourceText = text;
    // Source selection/style notifications must not roll back a pending
    // debounced visual edit or reparse the document with fresh block IDs.
    if (_isSyncing || !contentChanged) return;

    if (_richController != null) {
      final currentDocStr = _richController!.hasFrontmatter
          ? _richController!.toMarkdown()
          : _richController!.toJsonString();
      if (widget.controller.text != currentDocStr) {
        _isSyncing = true;
        try {
          _richController!.setContent(widget.controller.text);
        } finally {
          _isSyncing = false;
        }
      }
    }

    _syncActiveTableWithDocument();
    if (mounted) setState(() {});
  }

  void _syncActiveTableWithDocument() {
    if (_activeTable != null) {
      final docText = widget.controller.text;
      final reloaded = _tableParser.findTableAtOffset(docText, _activeTable!.sourceStart);
      if (reloaded != null) {
        _activeTable = reloaded;
        _activeTableController?.updateTableProjection(reloaded);
      } else {
        _deactivateTable();
        return; // _deactivateTable already calls setState
      }
      if (mounted) {
        setState(() {});
      }
    }
  }

  void _activateTable(MarkdownTable table, [TablePosition? position]) {
    if (widget.readOnly) return;

    _activeTableController?.removeListener(_onActiveTableChanged);
    _activeTableController?.dispose();

    _activeTable = table;
    final controller = MarkdownTableController(
      table: table,
      getDocumentValue: () => widget.controller.value,
      onUpdateDocument: (newVal) {
        widget.controller.value = newVal;
        widget.onChanged?.call(newVal.text);
      },
      initialPosition: position ?? const TablePosition(row: 0, column: 0),
      styles: widget.controller.styles,
    );
    _activeTableController = controller;
    controller.addListener(_onActiveTableChanged);

    widget.onActiveTargetChanged?.call(
      controller.cellController,
      controller.cellFocusNode,
    );

    setState(() {});
  }

  void _onActiveTableChanged() {
    if (!mounted || _activeTableController == null) return;
    widget.onActiveTargetChanged?.call(
      _activeTableController!.cellController,
      _activeTableController!.cellFocusNode,
    );
  }

  void _deactivateTable() {
    final ctrlToDispose = _activeTableController;
    ctrlToDispose?.removeListener(_onActiveTableChanged);
    _activeTableController = null;
    _activeTable = null;
    if (ctrlToDispose != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        ctrlToDispose.dispose();
      });
    }

    widget.onActiveTargetChanged?.call(
      widget.controller,
      widget.focusNode,
    );
    if (mounted) {
      setState(() {});
    }
  }

  void _applyFormat(TextEditingValue Function({required TextEditingValue value}) action) {
    final updated = action(value: widget.controller.value);
    widget.controller.value = updated;
    widget.onChanged?.call(widget.controller.text);
    if (!widget.focusNode.hasFocus) {
      widget.focusNode.requestFocus();
    }
  }

  Future<void> _promptLink(BuildContext context) async {
    final selection = widget.controller.selection;
    final text = widget.controller.text;
    var initialTitle = '';
    if (selection.isValid && !selection.isCollapsed) {
      final selStart = selection.start;
      final selEnd = selection.end;
      initialTitle = text.substring(selStart, selEnd);
    }

    final result = await LinkPromptDialog.show(
      context,
      initialTitle: initialTitle,
    );

    if (result != null) {
      final updated = MarkdownFormatter.createLink(
        value: widget.controller.value,
        url: result.url,
        title: result.title,
      );
      widget.controller.value = updated;
      widget.onChanged?.call(widget.controller.text);
      if (!widget.focusNode.hasFocus) {
        widget.focusNode.requestFocus();
      }
    }
  }

  void _handleTap() {
    final val = widget.controller.value;
    final text = val.text;
    final sel = val.selection;
    if (!sel.isValid) return;

    final cursor = sel.start;
    if (cursor < 0 || cursor > text.length) return;

    // Check if tapped inside a table
    final sourceText = widget.controller.text;
    final table = _tableParser.findTableAtOffset(sourceText, cursor);
    if (table != null && !widget.readOnly) {
      final pos = table.findPositionAtSourceOffset(cursor) ?? const TablePosition(row: 0, column: 0);
      _activateTable(table, pos);
      return;
    }

    // In Markdown mode, check if tapped on `- [ ]` or `- [x]`
    final newText = _computeChecklistToggle(text, cursor);
    if (newText != null) {
      widget.controller.value = TextEditingValue(
        text: newText,
        selection: sel,
      );
      widget.onChanged?.call(newText);
    }
  }

  /// P3-2: Handles a checklist tap inside a table-segmented text field. The
  /// segment owns its own [MarkdownEditingController] with segment-local
  /// offsets, so the toggle must be computed and written against [ctrl] (not
  /// the master controller). The segment's own listener propagates the edit
  /// back to the master document.
  void _handleSegmentTap(TextEditingController ctrl) {
    if (widget.readOnly) return;
    final sel = ctrl.selection;
    if (!sel.isValid) return;
    final cursor = sel.start;
    if (cursor < 0 || cursor > ctrl.text.length) return;
    final newText = _computeChecklistToggle(ctrl.text, cursor);
    if (newText != null) {
      ctrl.value = TextEditingValue(text: newText, selection: sel);
    }
  }

  /// Returns the full text with the checklist checkbox on the line containing
  /// [cursor] toggled, or `null` if the caret is not on a `- [ ]` / `- [x]`
  /// marker. Pure so both the master field and per-segment fields can reuse it.
  String? _computeChecklistToggle(String text, int cursor) {
    if (cursor < 0 || cursor > text.length) return null;
    var lineStart = 0;
    if (cursor > 0) {
      lineStart = text.lastIndexOf('\n', cursor - 1) + 1;
    }
    var lineEnd = text.indexOf('\n', cursor);
    if (lineEnd == -1) lineEnd = text.length;

    final line = text.substring(lineStart, lineEnd);
    final match = RegExp(r'^(\s*[-*+]\s*\[)([ xX])(\])').firstMatch(line);
    if (match == null) return null;

    final markerEnd = lineStart + match.end;
    if (cursor > markerEnd + 1) return null;
    final state = match.group(2);
    final newState = (state == 'x' || state == 'X') ? ' ' : 'x';
    final stateOffset = lineStart + (match.group(1)?.length ?? 3);
    return text.replaceRange(stateOffset, stateOffset + 1, newState);
  }

  @override
  Widget build(BuildContext context) {
    _sourceSegments.clear();
    if (widget.editingStyle == EditorEditingStyle.superEditor) {
      return QuietSuperEditor(
          allowRemoteLinkPreviews: widget.allowRemoteLinkPreviews,        controller: widget.superController,
        initialMarkdown: widget.controller.text,
        focusNode: widget.focusNode,
        readOnly: widget.readOnly,
        stripFrontmatter: widget.stripFrontmatter,
        hintText: widget.hintText,
        noteId: widget.noteId,
        onCaretPositionChanged: widget.onCaretPositionChanged,
        onPaste: widget.onPaste,
        onKeyEvent: widget.onKeyEvent,
        onChanged: (newMarkdown) {
          widget.controller.text = newMarkdown;
          widget.onChanged?.call(newMarkdown);
        },
      );
    }

    if (widget.editingStyle == EditorEditingStyle.wysiwyg) {
      if (RichDocumentController.isDocumentTooLargeForWysiwyg(widget.controller.text)) {
        _notifyLargeDocumentFallback(context);
      } else if (_richController != null) {
        return RichEditorSurface(
          key: _richSurfaceKey,
          controller: _richController!,
          focusNode: widget.focusNode,
          readOnly: widget.readOnly,
          hintText: widget.hintText,
          searchMatches: widget.visualSearchMatches,
          activeSearchIndex: widget.activeVisualSearchIndex,
          noteId: widget.noteId,
          onActiveTargetChanged: widget.onActiveTargetChanged,
          onKeyEvent: widget.onKeyEvent,
          onPaste: widget.onPaste,
          onChanged: (newVal) {
            _autosaveDebouncer.run(_flushRichContent);
          },
        );
      }
    }

    final colors = context.appColors;
    final text = widget.controller.text;

    // Fast path: Check for tables
    final tables = _tableParser.findTables(text);

    if (tables.isEmpty || text.length > 60000) {
      _segmentedSourceCaret = null;
      return _buildSingleTextField(context, colors);
    }

    return _buildSegmentedTableEditor(context, colors, tables);
  }

  Widget _buildSingleTextField(BuildContext context, AppColors colors) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyB, control: true): () =>
            _applyFormat(MarkdownFormatter.toggleBold),
        const SingleActivator(LogicalKeyboardKey.keyB, meta: true): () =>
            _applyFormat(MarkdownFormatter.toggleBold),
        const SingleActivator(LogicalKeyboardKey.keyI, control: true): () =>
            _applyFormat(MarkdownFormatter.toggleItalic),
        const SingleActivator(LogicalKeyboardKey.keyI, meta: true): () =>
            _applyFormat(MarkdownFormatter.toggleItalic),
        const SingleActivator(LogicalKeyboardKey.keyX, control: true, shift: true): () =>
            _applyFormat(MarkdownFormatter.toggleStrikethrough),
        const SingleActivator(LogicalKeyboardKey.keyX, meta: true, shift: true): () =>
            _applyFormat(MarkdownFormatter.toggleStrikethrough),
        const SingleActivator(LogicalKeyboardKey.backquote, control: true): () =>
            _applyFormat(MarkdownFormatter.toggleInlineCode),
        const SingleActivator(LogicalKeyboardKey.backquote, meta: true): () =>
            _applyFormat(MarkdownFormatter.toggleInlineCode),
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): () =>
            _promptLink(context),
        const SingleActivator(LogicalKeyboardKey.keyK, meta: true): () =>
            _promptLink(context),
        if (widget.onPaste != null) ...{
          const SingleActivator(LogicalKeyboardKey.keyV, control: true): widget.onPaste!,
          const SingleActivator(LogicalKeyboardKey.keyV, meta: true): widget.onPaste!,
        },
      },
      child: CodeBlockOverlay(
        controller: widget.controller,
        focusNode: widget.focusNode,
        readOnly: widget.readOnly,
        onChanged: widget.onChanged,
        child: TextField(
          controller: widget.controller,
          focusNode: widget.focusNode,
          readOnly: widget.readOnly,
          cursorColor: colors.accent,
          style: (widget.controller.styles?.body ?? AppTypography.editorBody).copyWith(
            color: colors.textPrimary,
          ),
          inputFormatters: const [MarkdownTextInputFormatter()],
          onTap: () {
            widget.onActiveTargetChanged?.call(widget.controller, widget.focusNode);
            _handleTap();
          },
          contextMenuBuilder: _buildContextMenu,
          decoration: InputDecoration(
            hintText: widget.hintText,
            hintStyle: AppTypography.editorBody.copyWith(
              color: colors.textTertiary.withValues(alpha: 0.4),
            ),
            border: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: InputBorder.none,
            isDense: true,
            contentPadding: EdgeInsets.zero,
          ),
          maxLines: null,
          keyboardType: widget.keyboardType,
          textCapitalization: widget.textCapitalization,
          onChanged: (val) {
            widget.onChanged?.call(val);
          },
          scrollPadding: widget.scrollPadding,
        ),
      ),
    );
  }

  void _handleSegmentActiveTarget(TextEditingController ctrl, FocusNode fn) {
    if (_activeTable != null) {
      _deactivateTable();
    }
    widget.onActiveTargetChanged?.call(ctrl, fn);
  }

  GlobalKey<_TextSegmentFieldState> _sourceSegmentKey(int index, int start, int end) {
    final key = _sourceSegmentKeys.putIfAbsent(index, GlobalKey<_TextSegmentFieldState>.new);
    _sourceSegments.add((start: start, end: end, key: key));
    return key;
  }

  Widget _buildSegmentedTableEditor(
    BuildContext context,
    AppColors colors,
    List<MarkdownTable> tables,
  ) {
    final text = widget.controller.text;
    final children = <Widget>[];

    var currentOffset = 0;

    for (var i = 0; i < tables.length; i++) {
      final table = tables[i];

      // 1. Text segment before this table
      if (table.sourceStart > currentOffset) {
        final textBefore = text.substring(currentOffset, table.sourceStart);
        final segmentStart = currentOffset;
        final segmentEnd = table.sourceStart;

        children.add(
          _TextSegmentField(
            key: _sourceSegmentKey(i, segmentStart, segmentEnd),
            focusNode: children.whereType<_TextSegmentField>().isEmpty ? widget.focusNode : null,
            initialText: textBefore,
            styles: widget.controller.styles,
            readOnly: widget.readOnly,
            hintText: currentOffset == 0 ? widget.hintText : '',
            searchQuery: widget.searchQuery,
            editingStyle: widget.editingStyle,
            onPaste: widget.onPaste,
            onActiveTarget: _handleSegmentActiveTarget,
            onCaretMoved: (value) => _segmentedSourceCaret =
                segmentStart + value.selection.extentOffset,
            onTap: _handleSegmentTap,
            onChanged: (newSegText) {
              final newFullText = text.replaceRange(segmentStart, segmentEnd, newSegText);
              widget.controller.value = TextEditingValue(
                text: newFullText,
                selection: TextSelection.collapsed(offset: segmentStart + newSegText.length),
              );
              widget.onChanged?.call(newFullText);
            },
          ),
        );
      }

      // 2. Table segment
      final isActiveTable = _activeTable != null &&
          _activeTable!.sourceStart == table.sourceStart;

      if (isActiveTable && _activeTableController != null) {
        children.add(
          MarkdownTableEditor(
            key: ValueKey('table_editor_${_activeTableController.hashCode}'),
            controller: _activeTableController!,
            styles: widget.controller.styles,
            searchQuery: widget.searchQuery,
            onClose: _deactivateTable,
          ),
        );
      } else {
        children.add(
          MarkdownTableView(
            key: ValueKey('table_view_${table.sourceStart}'),
            table: table,
            styles: widget.controller.styles,
            readOnly: widget.readOnly,
            searchQuery: widget.searchQuery,
            onCellTap: (pos) => _activateTable(table, pos),
          ),
        );
      }

      currentOffset = table.sourceEnd;
    }

    // 3. Trailing text segment after last table
    if (currentOffset < text.length) {
      final trailingText = text.substring(currentOffset);
      final segmentStart = currentOffset;
      final segmentEnd = text.length;

      children.add(
        _TextSegmentField(
          key: _sourceSegmentKey(tables.length, segmentStart, segmentEnd),
          focusNode: children.whereType<_TextSegmentField>().isEmpty ? widget.focusNode : null,
          initialText: trailingText,
          styles: widget.controller.styles,
          readOnly: widget.readOnly,
          hintText: '',
          searchQuery: widget.searchQuery,
          editingStyle: widget.editingStyle,
          onPaste: widget.onPaste,
          onActiveTarget: _handleSegmentActiveTarget,
          onCaretMoved: (value) => _segmentedSourceCaret =
              segmentStart + value.selection.extentOffset,
          onTap: _handleSegmentTap,
          onChanged: (newSegText) {
            final newFullText = text.replaceRange(segmentStart, segmentEnd, newSegText);
            widget.controller.value = TextEditingValue(
              text: newFullText,
              selection: TextSelection.collapsed(offset: segmentStart + newSegText.length),
            );
            widget.onChanged?.call(newFullText);
          },
        ),
      );
    } else if (tables.isNotEmpty && currentOffset == text.length && !widget.readOnly) {
      children.add(
        _TextSegmentField(
          key: _sourceSegmentKey(tables.length, currentOffset, currentOffset),
          focusNode: children.whereType<_TextSegmentField>().isEmpty ? widget.focusNode : null,
          initialText: '',
          styles: widget.controller.styles,
          readOnly: widget.readOnly,
          hintText: 'Continue writing...',
          searchQuery: widget.searchQuery,
          editingStyle: widget.editingStyle,
          onPaste: widget.onPaste,
          onActiveTarget: _handleSegmentActiveTarget,
          onCaretMoved: (value) => _segmentedSourceCaret =
              text.length + (value.text.isEmpty ? 0 : 2) + value.selection.extentOffset,
          onChanged: (newSegText) {
            final newFullText = '$text\n\n$newSegText';
            widget.controller.value = TextEditingValue(
              text: newFullText,
              selection: TextSelection.collapsed(offset: newFullText.length),
            );
            widget.onChanged?.call(newFullText);
          },
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: children,
    );
  }

  Widget _buildContextMenu(BuildContext context, EditableTextState editableTextState) {
    final rawButtonItems = editableTextState.contextMenuButtonItems;
    final buttonItems = rawButtonItems.map((item) {
      if (item.type == ContextMenuButtonType.paste && widget.onPaste != null) {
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
    if (!widget.readOnly && taskAtCaret(widget.controller) != null) {
      buttonItems.add(
        ContextMenuButtonItem(
          label: 'Due date',
          onPressed: () {
            ContextMenuController.removeAny();
            editTaskDateAtCaret(context, widget.controller, widget.onChanged);
          },
        ),
      );
    }
    final isSelectionActive = !editableTextState.textEditingValue.selection.isCollapsed;
    final val = widget.controller.value;
    final currentLang = MarkdownHelper.getCodeBlockLanguageAtCursor(val);
    final codeLangButton = currentLang != null
        ? ContextMenuButtonItem(
            label: currentLang.isEmpty ? 'Select Language' : 'Language ($currentLang)',
            onPressed: () async {
              ContextMenuController.removeAny();
              final selected = await LanguageSelectorSheet.show(
                context,
                currentLanguageId: currentLang.isNotEmpty ? currentLang : null,
                title: 'Select Code Language',
              );
              if (selected != null) {
                final updated = MarkdownHelper.changeCodeBlockLanguage(
                  value: widget.controller.value,
                  newLanguage: selected.id,
                );
                widget.controller.value = updated;
                widget.onChanged?.call(updated.text);
                if (!widget.focusNode.hasFocus) {
                  widget.focusNode.requestFocus();
                }
              }
            },
          )
        : null;

    final currentHeadingLevel = MarkdownHelper.getHeadingLevelAt(val);
    final headingLevelButton = currentHeadingLevel != null
        ? ContextMenuButtonItem(
            label: 'Heading (H$currentHeadingLevel)',
            onPressed: () {
              ContextMenuController.removeAny();
              MarkdownHeadingActionSheet.show(
                context,
                currentLevel: currentHeadingLevel,
                onSelectLevel: (newLevel) {
                  final updated = MarkdownHelper.setHeadingLevelAt(
                    value: widget.controller.value,
                    level: newLevel,
                  );
                  widget.controller.value = updated;
                  widget.onChanged?.call(updated.text);
                  if (!widget.focusNode.hasFocus) {
                    widget.focusNode.requestFocus();
                  }
                },
                onConvertToParagraph: () {
                  final updated = MarkdownHelper.setHeadingLevelAt(
                    value: widget.controller.value,
                    level: 0,
                  );
                  widget.controller.value = updated;
                  widget.onChanged?.call(updated.text);
                  if (!widget.focusNode.hasFocus) {
                    widget.focusNode.requestFocus();
                  }
                },
                onCycleLevel: () {
                  final updated = MarkdownHelper.cycleHeading(widget.controller.value);
                  widget.controller.value = updated;
                  widget.onChanged?.call(updated.text);
                  if (!widget.focusNode.hasFocus) {
                    widget.focusNode.requestFocus();
                  }
                },
              );
            },
          )
        : null;

    if (isSelectionActive) {
      final formattingButtons = [
        ?headingLevelButton,
        ?codeLangButton,
        ContextMenuButtonItem(
          label: 'Bold',
          onPressed: () {
            ContextMenuController.removeAny();
            _applyFormat(MarkdownFormatter.toggleBold);
          },
        ),
        ContextMenuButtonItem(
          label: 'Italic',
          onPressed: () {
            ContextMenuController.removeAny();
            _applyFormat(MarkdownFormatter.toggleItalic);
          },
        ),
        ContextMenuButtonItem(
          label: 'Strike',
          onPressed: () {
            ContextMenuController.removeAny();
            _applyFormat(MarkdownFormatter.toggleStrikethrough);
          },
        ),
        ContextMenuButtonItem(
          label: 'Code',
          onPressed: () {
            ContextMenuController.removeAny();
            _applyFormat(MarkdownFormatter.toggleInlineCode);
          },
        ),
        ContextMenuButtonItem(
          label: 'Link',
          onPressed: () {
            ContextMenuController.removeAny();
            _promptLink(context);
          },
        ),
        if (widget.onNoteLinkPrompt != null)
          ContextMenuButtonItem(
            label: 'Note Link',
            onPressed: () {
              ContextMenuController.removeAny();
              widget.onNoteLinkPrompt!();
            },
          ),
        ContextMenuButtonItem(
          label: 'Checklist',
          onPressed: () {
            ContextMenuController.removeAny();
            _applyFormat(MarkdownFormatter.toggleChecklist);
          },
        ),
        ContextMenuButtonItem(
          label: 'Bullet List',
          onPressed: () {
            ContextMenuController.removeAny();
            _applyFormat(MarkdownFormatter.toggleBulletList);
          },
        ),
        ContextMenuButtonItem(
          label: 'Numbered List',
          onPressed: () {
            ContextMenuController.removeAny();
            _applyFormat(MarkdownFormatter.toggleOrderedList);
          },
        ),
        ContextMenuButtonItem(
          label: 'Quote',
          onPressed: () {
            ContextMenuController.removeAny();
            final updated = MarkdownHelper.toggleLinePrefix(value: widget.controller.value, prefix: '> ');
            widget.controller.value = updated;
            widget.onChanged?.call(updated.text);
            if (!widget.focusNode.hasFocus) {
              widget.focusNode.requestFocus();
            }
          },
        ),
      ];

      return AdaptiveTextSelectionToolbar.buttonItems(
        anchors: editableTextState.contextMenuAnchors,
        buttonItems: [
          ...formattingButtons,
          ...buttonItems,
        ],
      );
    }

    final insertButtons = [
      if (!widget.readOnly) ...[
        ContextMenuButtonItem(
          label: 'Insert Checklist',
          onPressed: () {
            ContextMenuController.removeAny();
            _applyFormat(MarkdownFormatter.toggleChecklist);
          },
        ),
        ContextMenuButtonItem(
          label: 'Insert Bullet List',
          onPressed: () {
            ContextMenuController.removeAny();
            _applyFormat(MarkdownFormatter.toggleBulletList);
          },
        ),
        ContextMenuButtonItem(
          label: 'Insert Numbered List',
          onPressed: () {
            ContextMenuController.removeAny();
            _applyFormat(MarkdownFormatter.toggleOrderedList);
          },
        ),
        ContextMenuButtonItem(
          label: 'Insert Quote',
          onPressed: () {
            ContextMenuController.removeAny();
            final updated = MarkdownHelper.toggleLinePrefix(value: widget.controller.value, prefix: '> ');
            widget.controller.value = updated;
            widget.onChanged?.call(updated.text);
            if (!widget.focusNode.hasFocus) {
              widget.focusNode.requestFocus();
            }
          },
        ),
        ContextMenuButtonItem(
          label: 'Insert Code Block',
          onPressed: () {
            ContextMenuController.removeAny();
            final updated = MarkdownHelper.insertCodeBlock(widget.controller.value);
            widget.controller.value = updated;
            widget.onChanged?.call(updated.text);
            if (!widget.focusNode.hasFocus) {
              widget.focusNode.requestFocus();
            }
          },
        ),
        ContextMenuButtonItem(
          label: 'Insert Divider',
          onPressed: () {
            ContextMenuController.removeAny();
            final updated = MarkdownHelper.insertHorizontalRule(widget.controller.value);
            widget.controller.value = updated;
            widget.onChanged?.call(updated.text);
            if (!widget.focusNode.hasFocus) {
              widget.focusNode.requestFocus();
            }
          },
        ),
      ],
    ];

    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editableTextState.contextMenuAnchors,
      buttonItems: [
        ?headingLevelButton,
        ?codeLangButton,
        ...insertButtons,
        ...buttonItems,
      ],
    );
  }
}

/// A lightweight text segment editor for non-table regions surrounding Markdown tables.
class _TextSegmentField extends StatefulWidget {
  const _TextSegmentField({
    super.key,
    required this.initialText,
    required this.styles,
    this.focusNode,
    required this.readOnly,
    required this.hintText,
    required this.onChanged,
    this.searchQuery,
    this.editingStyle = EditorEditingStyle.markdown,
    this.onTap,
    this.onActiveTarget,
    required this.onCaretMoved,
    this.onPaste,
  });

  final String initialText;
  final dynamic styles;
  final FocusNode? focusNode;
  final bool readOnly;
  final String hintText;
  final ValueChanged<String> onChanged;
  final String? searchQuery;
  final EditorEditingStyle editingStyle;
  final void Function(TextEditingController controller)? onTap;
  final void Function(TextEditingController controller, FocusNode focusNode)? onActiveTarget;
  final ValueChanged<TextEditingValue> onCaretMoved;
  final VoidCallback? onPaste;

  @override
  State<_TextSegmentField> createState() => _TextSegmentFieldState();
}

class _TextSegmentFieldState extends State<_TextSegmentField> {
  late final MarkdownEditingController _sourceController;
  late FocusNode _focusNode;

  void focusAtOffset(int offset) {
    _sourceController.selection = TextSelection.collapsed(
      offset: offset.clamp(0, _sourceController.text.length),
    );
    _focusNode.requestFocus();
  }

  @override
  void initState() {
    super.initState();
    _sourceController = MarkdownEditingController(
      text: widget.initialText,
      styles: widget.styles,
    );
    _focusNode = widget.focusNode ?? FocusNode();
    _focusNode.addListener(_handleFocusChanged);
    _sourceController.addListener(_onTextChanged);
  }

  void _handleFocusChanged() {
    if (_focusNode.hasFocus) {
      _publishCaret();
      widget.onActiveTarget?.call(_sourceController, _focusNode);
    }
  }

  @override
  void didUpdateWidget(_TextSegmentField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      _focusNode.removeListener(_handleFocusChanged);
      if (oldWidget.focusNode == null) _focusNode.dispose();
      _focusNode = widget.focusNode ?? FocusNode();
      _focusNode.addListener(_handleFocusChanged);
    }
    if (oldWidget.initialText != widget.initialText &&
        widget.initialText != _sourceController.text) {
      // Preserve cursor position when text is updated externally.
      // Setting .text directly resets the selection to end-of-text,
      // causing the cursor to jump on every keystroke.
      final currentSelection = _sourceController.selection;
      final clampedOffset = currentSelection.isValid
          ? currentSelection.baseOffset.clamp(0, widget.initialText.length)
          : widget.initialText.length;
      _sourceController.value = TextEditingValue(
        text: widget.initialText,
        selection: TextSelection.collapsed(offset: clampedOffset),
      );
    }
    if (oldWidget.styles != widget.styles) {
      _sourceController.styles = widget.styles;
    }
    if (oldWidget.searchQuery != widget.searchQuery) {
      _sourceController.searchQuery = widget.searchQuery;
    }
  }

  @override
  void dispose() {
    _focusNode.removeListener(_handleFocusChanged);
    _sourceController.removeListener(_onTextChanged);
    _sourceController.dispose();
    if (widget.focusNode == null) _focusNode.dispose();
    super.dispose();
  }

  void _onTextChanged() {
    if (_sourceController.text != widget.initialText) {
      widget.onChanged(_sourceController.text);
    }
    _publishCaret();
  }

  void _publishCaret() {
    final offset = _sourceController.selection.extentOffset;
    if (_focusNode.hasFocus && offset >= 0) widget.onCaretMoved(_sourceController.value);
  }

  Widget _buildContextMenu(BuildContext context, EditableTextState editableTextState) {
    final rawButtonItems = editableTextState.contextMenuButtonItems;
    final buttonItems = rawButtonItems.map((item) {
      if (item.type == ContextMenuButtonType.paste && widget.onPaste != null) {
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
    if (!widget.readOnly && taskAtCaret(_sourceController) != null) {
      buttonItems.add(
        ContextMenuButtonItem(
          label: 'Due date',
          onPressed: () {
            ContextMenuController.removeAny();
            editTaskDateAtCaret(context, _sourceController, widget.onChanged);
          },
        ),
      );
    }
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editableTextState.contextMenuAnchors,
      buttonItems: buttonItems,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return CallbackShortcuts(
      bindings: {
        if (widget.onPaste != null) ...{
          const SingleActivator(LogicalKeyboardKey.keyV, control: true): widget.onPaste!,
          const SingleActivator(LogicalKeyboardKey.keyV, meta: true): widget.onPaste!,
        },
      },
      child: TextField(
        controller: _sourceController,
        focusNode: _focusNode,
        readOnly: widget.readOnly,
        cursorColor: colors.accent,
        style: (widget.styles?.body ?? AppTypography.editorBody).copyWith(
          color: colors.textPrimary,
        ),
        inputFormatters: const [MarkdownTextInputFormatter()],
        maxLines: null,
        onTap: () {
          widget.onActiveTarget?.call(_sourceController, _focusNode);
          widget.onTap?.call(_sourceController);
        },
        contextMenuBuilder: _buildContextMenu,
        decoration: InputDecoration(
          hintText: widget.hintText,
          border: InputBorder.none,
          isDense: true,
          contentPadding: EdgeInsets.zero,
        ),
      ),
    );
  }
}
