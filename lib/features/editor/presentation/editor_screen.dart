import 'dart:async';
import '../domain/document_selection.dart';
import '../domain/rich_document.dart';
import '../../tasks/application/task_editor_bridge.dart';
import '../../tasks/domain/task_document.dart';
import '../../tasks/domain/task_item.dart';
import '../../notes/application/workspace_commands.dart';
import '../../email_import/application/email_editor_bridge.dart';
import '../../email_import/presentation/email_workspace_actions.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import '../../../app/theme/app_colors.dart';
import '../../../app/theme/app_radii.dart';
import '../../../app/theme/app_spacing.dart';
import '../../../app/theme/app_typography.dart';
import '../../../core/attachments/attachment_provider.dart';
import '../../../core/database/app_database.dart';
import '../../../core/documents/document_models.dart';
import '../../../core/documents/document_provider.dart';
import '../../../core/documents/presentation/document_viewer_screen.dart';
import '../../../core/markdown/markdown_preview.dart';
import '../../../core/utils/linux_clipboard_helper.dart';
import '../../../core/utils/web_url_helper.dart';
import '../../../core/web_clipper/link_title_fetcher.dart';
import '../../../core/web_clipper/link_preview_baker.dart';
import '../../../core/widgets/intelligent_heading_scrollbar.dart';
import '../../../core/sync/sync_provider.dart';
import '../../../core/widgets/quiet_icon_button.dart';
import '../../../core/widgets/desktop_smooth_scroll.dart';
import '../../../core/widgets/quiet_adaptive_modal.dart';
import '../../../features/web_clipper/presentation/web_snapshot_viewer_screen.dart';
import '../../notes/application/notes_provider.dart';
import '../../notes/domain/note_model.dart';
import '../../notes/domain/note_version_model.dart';
import '../../onboarding/presentation/widgets/first_note_tips_card.dart';
import '../../templates/application/template_providers.dart';
import '../../templates/application/template_service.dart';
import '../../templates/presentation/widgets/template_dialogs.dart';
import '../application/editor_provider.dart';
import '../application/markdown_editing_controller.dart';
import '../application/markdown_table_formatter.dart';
import '../application/rich_document_controller.dart';
import '../application/typewriter_scroll_coordinator.dart';
import '../application/undo_redo_manager.dart';
import '../application/version_session_tracker.dart';
import 'widgets/editor_stats_dialog.dart';
import 'widgets/formatting_toolbar.dart';
import 'widgets/in_note_search_bar.dart';
import 'widgets/markdown_editor.dart';
import 'widgets/password_unlock_view.dart';
import 'widgets/table/table_insert_dialog.dart';
import 'widgets/tag_editor_bar.dart';
import 'widgets/version_history_sheet.dart';
import '../../notes/presentation/widgets/note_password_dialogs.dart';
import '../../notes/presentation/widgets/pull_down_search_reveal.dart';
import '../../scanner/presentation/document_scanner_screen.dart';
import '../../../core/image_processing/image_compression_service.dart';
import '../../settings/domain/default_settings.dart';
import '../../settings/application/default_settings_provider.dart';
import '../../settings/application/settings_provider.dart';
import '../../settings/application/typography_provider.dart';
import 'widgets/image_compression_dialog.dart';
import '../domain/editor_editing_style.dart';
import '../domain/frontmatter_document.dart';
import '../application/frontmatter_editor_helper.dart';
import '../application/quiet_super_editor_controller.dart';
import 'widgets/frontmatter_properties_section.dart';
import '../../journal/presentation/widgets/backfill_place_nudge.dart';
import '../domain/markdown_styles.dart';
import 'package:flutter/rendering.dart';

import '../../../core/note_links/note_link_provider.dart';
import '../../../core/note_links/note_link_search_service.dart';
import '../application/markdown_formatter.dart';
import '../application/note_link_autocomplete_trigger.dart';
import 'widgets/note_link_inline_overlay.dart';
import '../application/tag_autocomplete_trigger.dart';
import '../application/tag_search_service.dart';
import 'widgets/tag_inline_overlay.dart';
import '../../tags/application/tag_providers.dart';
import '../../tags/domain/tag_model.dart';
import '../../../core/markdown/markdown_helper.dart';
import '../../../core/utils/platform_layout_helper.dart';
import 'widgets/link_prompt_dialog.dart';
import 'widgets/slash_command/slash_command_item.dart';
import 'widgets/slash_command/slash_command_overlay_controller.dart';
import '../application/slash_command_trigger.dart';

import '../../../core/utils/font_family_helper.dart';
import '../../../core/utils/tag_parser.dart';
import '../../../core/syntax/application/syntax_provider.dart';
import '../../export/application/export_provider.dart';
import '../../export/application/note_image_rasterizer.dart';
import '../../export/domain/export_models.dart';
import '../../export/presentation/export_note_sheet.dart';
import '../../share/presentation/share_note_sheet.dart';
import '../../share/presentation/share_warning_dialog.dart';
import '../../../core/attachments/attachment_type_resolver.dart';
import '../../../core/audio/application/audio_duration_helper.dart';
import '../../../core/audio/application/audio_journal_provider.dart';
import '../../../core/audio/presentation/audio_recording_bar.dart';
import '../../../core/uri/quiet_paper_uri.dart';
import '../../../core/speech/application/speech_provider.dart';
import '../../../core/speech/application/speech_text_insertion_helper.dart';
import '../../../core/speech/presentation/speech_download_dialog.dart';
import '../../../core/speech/presentation/speech_recording_bar.dart';
import '../../tags/domain/phosphor_icons.dart';
import 'widgets/editor_quick_actions_bar.dart';
import 'active_inspector_provider.dart';
import 'widgets/editor_inspector_pane.dart';

enum _OverflowMenuPage { main, insert, share, privacy, editorStyle }

class EditorScreen extends ConsumerStatefulWidget {
  const EditorScreen({
    super.key,
    required this.note,
    this.autoFocusBody = false,
    this.initialPreviewMode = false,
    this.showFirstNoteTips = false,
    this.onClose,
    this.onOpenLinkedNote,
    this.initialTask,
  });

  final TaskItem? initialTask;

  final Note note;
  final bool autoFocusBody;
  final bool initialPreviewMode;
  final bool showFirstNoteTips;
  final VoidCallback? onClose;
  final void Function(Note note, {bool initialPreviewMode})? onOpenLinkedNote;

  @override
  ConsumerState<EditorScreen> createState() => _EditorScreenState();
}


class _EditorScreenState extends ConsumerState<EditorScreen>
    with WidgetsBindingObserver, SingleTickerProviderStateMixin {
  late final TextEditingController _titleController;
  late final MarkdownEditingController _contentController;
  late final FocusNode _titleFocusNode;
  late final FocusNode _contentFocusNode;
  late final ScrollController _scrollController;
  late final UndoRedoManager _undoRedoManager;
  late final VersionSessionTracker _sessionTracker;
  bool _firstNoteTipsDismissed = false;

  // In-Note Search & Replace state & animations
  bool _isSearchVisible = false;
  bool _showReplace = false;
  late final TextEditingController _searchQueryController;
  late final FocusNode _searchQueryFocusNode;
  late final TextEditingController _replaceQueryController;
  late final FocusNode _replaceQueryFocusNode;
  late final AnimationController _searchAnimationController;
  late final Animation<double> _searchAnimation;
  late final Animation<Offset> _searchSlideAnimation;
  List<TextRange> _searchMatches = [];
  int _currentMatchIndex = 0;

  bool _isTitleManuallySet = false;
  String _lastAutoDerivedTitle = '';
  String _lastContentText = '';

  TextEditingController? _activeTargetController;
  FocusNode? _activeTargetFocusNode;
  RichDocumentController? _richDocumentController;
  final _bodyEditorKey = GlobalKey<MarkdownEditorState>();
  final _superEditorController = QuietSuperEditorController();
  late final TypewriterScrollCoordinator _typewriterCoordinator;
  final GlobalKey _viewportKey = GlobalKey();
  late final EmailEditorBridge _emailBridge;
  late final TaskEditorBridge _taskBridge;
  Timer? _taskHighlightTimer;
  Route<dynamic>? _commandRoute;
  late final WorkspaceCommands _workspaceCommands;
  Future<Note?> _prepareEmailPreview() async {
    if (!mounted) return null;
    _bodyEditorKey.currentState?.flushPendingChanges();
    final notifier = ref.read(editorProviderFamily(_editorParams).notifier);
    if (_richDocumentController != null && _isWysiwyg &&
        _richDocumentController!.isDirty) {
      notifier.updateContent(
        _richDocumentController!.hasFrontmatter
            ? _richDocumentController!.toMarkdown()
            : _richDocumentController!.toJsonString(),
      );
    }
    await notifier.flushPendingChanges();
    if (!mounted) return null;
    final state = ref.read(editorProviderFamily(_editorParams));
    if (state.isDirty || state.isSaving) throw StateError('Editor save pending');
    return state.note;
  }

  Future<Note> _prepareTask() async {
    final state = ref.read(editorProviderFamily(_editorParams));
    if (state.isReadOnly ||
        !state.isUnlocked ||
        state.activePassword != null ||
        state.note.isPasswordProtected) {
      throw const StaleTask('This note cannot be changed from Tasks.');
    }
    if (!_contentController.value.composing.isCollapsed ||
        !(_activeTargetController?.value.composing.isCollapsed ?? true) ||
        _superEditorController.hasComposition) {
      throw const StaleTask('Finish composing text in the editor, then retry.');
    }
    final note = await _prepareEmailPreview();
    if (note == null) throw const StaleTask();
    return note;
  }

  Future<Note> _mutateTask(String Function(Note) transform) async {
    final note = await _prepareTask();
    return ref.read(databaseProvider).transaction(() async {
      final latest = await ref
          .read(notesRepositoryProvider)
          .getNoteById(note.id);
      if (latest == null ||
          !latest.isActive ||
          latest.isPasswordProtected ||
          latest.content != note.content || latest.title != note.title ||
          latest.isPinned != note.isPinned || latest.journalDate != note.journalDate ||
          latest.tags.toSet().difference(note.tags.toSet()).isNotEmpty ||
          note.tags.toSet().difference(latest.tags.toSet()).isNotEmpty) {
        throw const StaleTask();
      }
      final content = transform(note);
      if (content == note.content) return note;
      if (_isWysiwyg && _richDocumentController != null) {
        final selection = _richDocumentController!.selection;
        _richDocumentController!.setContent(content);
        _richDocumentController!.updateSelection(selection);
      } else if (_superEditorController.isAttached) {
        _superEditorController.applyTaskContent(note.markdownContent, content);
      } else {
        final selection = _contentController.selection;
        final projected = note.copyWith(content: content).markdownContent;
        _contentController.value = TextEditingValue(
          text: projected,
          selection: selection.isValid
              ? TextSelection(
                  baseOffset: selection.baseOffset.clamp(0, projected.length),
                  extentOffset: selection.extentOffset.clamp(
                    0,
                    projected.length,
                  ),
                )
              : const TextSelection.collapsed(offset: 0),
        );
      }
      final notifier = ref.read(editorProviderFamily(_editorParams).notifier);
      // The Super Editor callback publishes its actual serialization, preserving
      // its current nodes and undo entry. Other modes already use canonical data.
      if (!_superEditorController.isAttached) notifier.updateContent(content);
      await notifier.flushPendingChanges();
      final saved = ref.read(editorProviderFamily(_editorParams));
      if (saved.isDirty || saved.isSaving) {
        throw const StaleTask(
          'Task could not be saved. Your editor changes are retained; retry saving.',
        );
      }
      return saved.note;
    });
  }

  void _revealTask(TaskItem item) {
    if (!mounted || item.note.id != widget.note.id) return;
    try {
      final state = ref.read(editorProviderFamily(_editorParams));
      if(state.isPreviewMode) {
        ref.read(editorProviderFamily(_editorParams).notifier).togglePreviewMode();
        WidgetsBinding.instance.addPostFrameCallback((_) {if(mounted) _revealTask(item);});
        return;
      }
      _taskHighlightTimer?.cancel();
      final content = state.note.content;
      final target = TaskDocument.resolve(
        content,
        expectedVersion: item.version,
        ordinal: item.occurrence.ordinal,
        taskId: item.occurrence.metadata?.id,
      );
      if (_isWysiwyg && _richDocumentController != null) {
        final controller = _richDocumentController!;
        final liveTasks = TaskDocument.extract(controller.toJsonString());
        final richTarget = target.metadata == null
            ? liveTasks[target.ordinal]
            : liveTasks.singleWhere(
                (t) => t.metadata?.id == target.metadata!.id,
              );
        final block = controller.document.blocks[richTarget.start];
        final selection = RichDocumentSelection(base:RichDocumentPosition(blockIndex:richTarget.start,blockId:block.id,offset:0),extent:RichDocumentPosition(blockIndex:richTarget.start,blockId:block.id,offset:block.plainText.length));
        controller.updateSelection(selection);
        _taskHighlightTimer=Timer(const Duration(seconds:2),(){if(mounted && controller.selection==selection) controller.updateSelection(RichDocumentSelection.collapsed(selection.base));});
      } else if (_superEditorController.isAttached) {
        _superEditorController.revealTask(target.ordinal);
        _contentFocusNode.requestFocus();
      } else {
        final projected = TaskDocument.extract(_contentController.text);
        final sourceTarget = projected[target.ordinal];
        _contentController.selection = TextSelection(
          baseOffset: sourceTarget.checkOffset - 1,
          extentOffset: sourceTarget.checkOffset + 2,
        );
        _contentFocusNode.requestFocus();
        final selection=_contentController.selection;
        _taskHighlightTimer=Timer(const Duration(seconds:2),(){if(mounted && _contentController.selection==selection) _contentController.selection=TextSelection.collapsed(offset:selection.baseOffset);});
      }
      final sourceTask = TaskDocument.extract(state.note.markdownContent);
      if (target.ordinal < sourceTask.length) {
        _scrollToMatch(
          TextRange(
            start: sourceTask[target.ordinal].start,
            end: sourceTask[target.ordinal].end,
          ),
        );
      }
    } on StaleTask catch (e) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  void _acceptEmailAppend(Note note) {
    if(!mounted || note.id != widget.note.id) return;
    final selection = _contentController.selection;
    final richSelection = _richDocumentController?.selection;
    _contentController.removeListener(_onContentChanged);
    _lastContentText=note.content;
    _contentController.value=TextEditingValue(text:note.content,selection:selection.isValid ? selection : const TextSelection.collapsed(offset:0));
    _contentController.addListener(_onContentChanged);
    if(richSelection!=null) _richDocumentController?.updateSelection(richSelection);
    ref.read(editorProviderFamily(_editorParams).notifier).acceptImportedNote(note);
    setState(() {});
  }
  bool _isDraggingOver = false;
  bool _isDeactivated = false;
  final _overflowButtonKey = GlobalKey();

  @override
  void deactivate() {
    _isDeactivated = true;
    super.deactivate();
  }

  @override
  void initState() {
    super.initState();
    _workspaceCommands = ref.read(workspaceCommandsProvider);
    _emailBridge=EmailEditorBridge(prepare:_prepareEmailPreview,accept:_acceptEmailAppend);
    _emailBridge.attach();
    _taskBridge = TaskEditorBridge(
      noteId: widget.note.id,
      prepare: _prepareTask,
      apply: _mutateTask,
      reveal: _revealTask,
    );
    _taskBridge.attach();
    if (widget.initialTask != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _revealTask(widget.initialTask!);
      });
    }
    WidgetsBinding.instance.addObserver(this);

    final frontmatterDoc = FrontmatterEditorHelper.parse(widget.note.content);
    _isTitleManuallySet = widget.note.title.trim().isNotEmpty ||
        (frontmatterDoc.title?.trim().isNotEmpty == true);
    _lastAutoDerivedTitle = widget.note.title.isEmpty
        ? (frontmatterDoc.title?.isNotEmpty == true
            ? frontmatterDoc.title!
            : Note.deriveTitle(widget.note.content))
        : '';
    final initialTitle = frontmatterDoc.title?.isNotEmpty == true
        ? frontmatterDoc.title!
        : (widget.note.title.isNotEmpty
            ? widget.note.title
            : _lastAutoDerivedTitle);

    _titleController = TextEditingController(text: initialTitle);
    final initialBody = _editorBodyProjection(widget.note);
    _contentController = MarkdownEditingController(text: initialBody);
    _lastContentText = initialBody;
    _titleFocusNode = FocusNode(onKeyEvent: _handleTitleKeyEvent);
    _contentFocusNode = FocusNode();
    _activeTargetController = _contentController;
    _activeTargetFocusNode = _contentFocusNode;
    _activeTargetController?.addListener(_onTargetChanged);
    _scrollController = ScrollController();
    _typewriterCoordinator = TypewriterScrollCoordinator(
      scrollController: _scrollController,
      viewportKey: _viewportKey,
    );

    _undoRedoManager = UndoRedoManager();
    _undoRedoManager.initialize(_contentController.value);
    _undoRedoManager.addListener(() {
      if (mounted) setState(() {});
    });

    _sessionTracker = VersionSessionTracker(widget.note);

    _searchQueryController = TextEditingController();
    _searchQueryFocusNode = FocusNode();
    _replaceQueryController = TextEditingController();
    _replaceQueryFocusNode = FocusNode();

    _searchAnimationController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 280),
      reverseDuration: const Duration(milliseconds: 220),
    );
    _searchAnimation = CurvedAnimation(
      parent: _searchAnimationController,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    _searchSlideAnimation = Tween<Offset>(
      begin: const Offset(0.0, -0.25),
      end: Offset.zero,
    ).animate(_searchAnimation);

    _searchQueryController.addListener(_onSearchQueryChanged);

    _titleController.addListener(_onTitleChanged);
    _contentController.addListener(_onContentChanged);

    _titleFocusNode.addListener(_onFocusChanged);
    _contentFocusNode.addListener(_onFocusChanged);

    if (widget.autoFocusBody) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          if (_titleController.text.isEmpty) {
            _titleFocusNode.requestFocus();
          } else {
            _contentFocusNode.requestFocus();
          }
        }
      });
    }

    // Warm up speech model in background for instantaneous dictation
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      try {
        final speechManager = ref.read(speechModelManagerProvider);
        final status = await speechManager.checkStatus();
        if (status.isInstalled && status.modelPath != null) {
          final engine = ref.read(speechRecognitionEngineProvider);
          await engine.initialize(modelPath: status.modelPath!);
        }
      } catch (_) {}
    });

    // Link previews: bake any lone-line URLs on open (Smart web links ON only).
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybeBakeLinkPreviews());
  }


  @override
  void didUpdateWidget(EditorScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialTask != null &&
        widget.initialTask != oldWidget.initialTask) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _revealTask(widget.initialTask!);
      });
    }
    if (oldWidget.note.id != widget.note.id) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          ref.read(activeInspectorProvider.notifier).close();
        }
      });
      _isTitleManuallySet = widget.note.title.trim().isNotEmpty;
      _lastAutoDerivedTitle = widget.note.title.isEmpty
          ? Note.deriveTitle(widget.note.content)
          : '';
      final newTitle = widget.note.title.isNotEmpty
          ? widget.note.title
          : _lastAutoDerivedTitle;

      _titleController.text = newTitle;
      _lastContentText = _editorBodyProjection(widget.note);
      _contentController.text = _lastContentText;
      // Re-bake link previews for the newly opened note (Smart web links ON).
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _maybeBakeLinkPreviews());
      if (_isSearchVisible && _searchQueryController.text.isNotEmpty) {
        _recalculateMatches(_searchQueryController.text);
      }
      if (widget.autoFocusBody) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) {
            if (_titleController.text.isEmpty) {
              _titleFocusNode.requestFocus();
            } else {
              _contentFocusNode.requestFocus();
            }
          }
        });
      }
    } else {
      if (oldWidget.note.content != widget.note.content &&
          !_contentFocusNode.hasFocus) {
        _lastContentText = _editorBodyProjection(widget.note);
        _contentController.text = _lastContentText;
        if (!_isTitleManuallySet && widget.note.title.isEmpty) {
          final autoTitle = Note.deriveTitle(widget.note.content);
          _lastAutoDerivedTitle = autoTitle;
          _titleController.text = autoTitle;
        }
      }
      if (oldWidget.note.title != widget.note.title &&
          !_titleFocusNode.hasFocus) {
        _titleController.text = widget.note.title;
        _isTitleManuallySet = widget.note.title.trim().isNotEmpty;
      }
    }
  }

  // Source and Super Editor consume Markdown. Project canonical rich JSON for
  // display without publishing a content mutation merely by opening a note.
  // The notifier retains the original bytes until an actual document edit.
  String _editorBodyProjection(Note note) {
    final style = ref
        .read(editorProviderFamily(_editorParams))
        .effectiveEditingStyle(ref.read(editorEditingStyleProvider));
    return note.isRichText && style != EditorEditingStyle.wysiwyg
        ? note.markdownContent
        : note.content;
  }

  bool _exitInProgress = false;
  bool _allowExit = false;

  Future<void> _requestExit() async {
    if (_exitInProgress) return;
    _exitInProgress = true;
    try {
      _bodyEditorKey.currentState?.flushPendingChanges();
      await _commitSessionVersionIfNeeded();
      if (!mounted) return;
      await ref.read(editorProviderFamily(_editorParams).notifier).handleExitCleanup();
      if (!mounted) return;
      setState(() => _allowExit = true);
      if (widget.onClose != null) {
        widget.onClose!();
      } else {
        Navigator.of(context).pop();
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Could not save this note. Please try closing it again.'),
        ));
      }
    } finally {
      _exitInProgress = false;
    }
  }

  Future<void> _runNoteProtectionChange(
    Future<void> Function() operation, {
    String? successMessage,
  }) async {
    try {
      _bodyEditorKey.currentState?.flushPendingChanges();
      await operation();
      if (mounted && successMessage != null) {
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(successMessage),
          duration: const Duration(seconds: 2),
        ));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Could not save note protection. Keep this note open and try again.'),
        ));
      }
    }
  }

  EditorParams get _editorParams => EditorParams(
        widget.note,
        initialPreviewMode: widget.initialPreviewMode,
      );

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      _bodyEditorKey.currentState?.flushPendingChanges();
      ref.read(editorProviderFamily(_editorParams).notifier).saveNow();
      _commitSessionVersionIfNeeded();
    }
  }

  void _setActiveTarget(TextEditingController ctrl, FocusNode fn) {
    if (_activeTargetController != ctrl) {
      _activeTargetController?.removeListener(_onTargetChanged);
      _activeTargetController = ctrl;
      _activeTargetController?.addListener(_onTargetChanged);
    }
    _activeTargetFocusNode = fn;
  }

  void _onTargetChanged() {
    if (_isWysiwyg && !_isTitleManuallySet && _activeTargetController != null) {
      final autoTitle = Note.deriveTitle(_activeTargetController!.text);
      if (_titleController.text != autoTitle) {
        _lastAutoDerivedTitle = autoTitle;
        _titleController.text = autoTitle;
        try {
          ref
              .read(editorProviderFamily(_editorParams).notifier)
              .updateTitle(autoTitle);
        } catch (_) {}
      }
    }
    _checkAutocompleteTrigger();
  }

  KeyEventResult _handleEditorKeyEvent(FocusNode node, KeyEvent event) {
    if (_slashCommandOverlayController?.isOpen == true) {
      final res = _slashCommandOverlayController!.handleKeyEvent(event);
      if (res == KeyEventResult.handled) return res;
    }
    if (_inlineAutocompleteController?.isOpen == true) {
      return _inlineAutocompleteController!.handleKeyEvent(event);
    }
    if (_tagAutocompleteController?.isOpen == true) {
      return _tagAutocompleteController!.handleKeyEvent(event);
    }
    if (event is KeyDownEvent &&
        (HardwareKeyboard.instance.isControlPressed ||
            HardwareKeyboard.instance.isMetaPressed) &&
        !HardwareKeyboard.instance.isShiftPressed &&
        !HardwareKeyboard.instance.isAltPressed &&
        event.logicalKey == LogicalKeyboardKey.keyV) {
      _handlePaste();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _handleTitleKeyEvent(FocusNode node, KeyEvent event) {
    if (!_isSuperEditor &&
        event is KeyDownEvent &&
        (event.logicalKey == LogicalKeyboardKey.enter ||
            event.logicalKey == LogicalKeyboardKey.numpadEnter) &&
        _titleController.value.composing.isCollapsed) {
      // Transfer focus before Linux forwards Enter to the native text-input
      // client. That client still belongs to the title until focus is applied.
      _focusBodyFromTitle();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _focusBodyFromTitle() {
    if (ref.read(editorProviderFamily(_editorParams)).isReadOnly) return;
    _titleController.clearComposing();
    if (_isSuperEditor) {
      _superEditorController.moveCaretToStart();
    } else if (_isWysiwyg) {
      _richDocumentController?.setSelectionFromGlobalOffset(0);
    } else {
      _contentController.selection = const TextSelection.collapsed(offset: 0);
    }
    _contentFocusNode.requestFocus();
  }

  void _onFocusChanged() {
    if (!_isWysiwyg && _contentFocusNode.hasFocus) {
      _setActiveTarget(_contentController, _contentFocusNode);
    }
    if (!_titleFocusNode.hasFocus && !_contentFocusNode.hasFocus) {
      ref.read(editorProviderFamily(_editorParams).notifier).saveNow();
    }
  }

  void _undo() {
    if (_isWysiwyg && _richDocumentController != null) {
      _richDocumentController!.undo();
      return;
    }
    final result = _undoRedoManager.undo(_contentController.value);
    if (result != null) {
      _restoreMarkdownHistory(result);
    }
  }

  void _redo() {
    if (_isWysiwyg && _richDocumentController != null) {
      _richDocumentController!.redo();
      return;
    }
    final result = _undoRedoManager.redo(_contentController.value);
    if (result != null) {
      _restoreMarkdownHistory(result);
    }
  }

  void _restoreMarkdownHistory(TextEditingValue value) {
    final selection = value.selection;
    _setActiveTarget(_contentController, _contentFocusNode);
    _contentController.value = value.copyWith(
      selection: selection.isValid
          ? TextSelection(
              baseOffset: selection.baseOffset.clamp(0, value.text.length),
              extentOffset: selection.extentOffset.clamp(0, value.text.length),
              affinity: selection.affinity,
              isDirectional: selection.isDirectional,
            )
          : TextSelection.collapsed(offset: value.text.length),
    );
    _onContentChanged();
    _contentFocusNode.requestFocus();
  }

  void _onRemoveTag(String tag) {
    final normalized = TagParser.normalizeTag(tag);
    final currentTitle = _titleController.text;
    final currentContent = _contentController.text;

    final newTitle = TagParser.removeTagFromText(currentTitle, normalized);
    final newContent = TagParser.removeTagFromText(currentContent, normalized);

    if (newTitle != currentTitle) {
      _titleController.text = newTitle;
    }
    if (newContent != currentContent) {
      _contentController.text = newContent;
      _undoRedoManager.pushAtomicEdit(_contentController.value);
    }

    ref.read(editorProviderFamily(_editorParams).notifier).removeTag(tag);
  }

  Future<void> _commitSessionVersionIfNeeded() async {
    _bodyEditorKey.currentState?.flushPendingChanges();
    final finalTitle = _titleController.text;
    final currentNote = ref.read(editorProviderFamily(_editorParams)).note;
    final finalContent = currentNote.content;
    final finalTags = currentNote.tags;

    if (_sessionTracker.isMeaningfulSession(
      finalTitle: finalTitle,
      finalContent: finalContent,
      finalTags: finalTags,
    )) {
      final repository = ref.read(notesRepositoryProvider);
      final nextNum = await repository.getNextVersionNumber(widget.note.id);
      final summary = _sessionTracker.generateSummary(
        finalTitle: finalTitle,
        finalContent: finalContent,
        finalTags: finalTags,
      );

      final version = NoteVersion(
        id: const Uuid().v4(),
        noteId: widget.note.id,
        versionNumber: nextNum,
        title: finalTitle,
        content: finalContent,
        tags: finalTags,
        createdAt: DateTime.now(),
        charCount: finalContent.length,
        wordCount: NoteVersion.countWords(finalContent),
        deltaSummary: summary,
        isDirty: true,
      );

      await repository.saveVersion(version);
      await repository.pruneVersions(widget.note.id, maxKeep: 50);

      final syncEngine = ref.read(syncEngineProvider);
      syncEngine.triggerSyncDebounced();
    }
  }

  Future<void> _restoreVersion(NoteVersion version) async {
    await _commitSessionVersionIfNeeded();

    setState(() {
      _titleController.text = version.title;
      _contentController.text = version.content;
      _isTitleManuallySet = version.title.trim().isNotEmpty;
    });

    final notifier = ref.read(editorProviderFamily(_editorParams).notifier);
    notifier.updateTitle(version.title);
    notifier.updateContent(version.content);
    notifier.setTags(version.tags);
    await notifier.saveNow();

    _undoRedoManager.initialize(_contentController.value);

    if (mounted) {
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Restored Version ${version.versionNumber}'),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  void _onTitleChanged() {
    if (!mounted || _isDeactivated) return;
    final currentTitle = _titleController.text;
    if (_titleFocusNode.hasFocus) {
      // User is actively editing the title field directly
      if (currentTitle != _lastAutoDerivedTitle) {
        _isTitleManuallySet = currentTitle.trim().isNotEmpty;
      }
      if (currentTitle.trim().isEmpty) {
        _isTitleManuallySet = false;
      }
    }

    // Sync with frontmatter title if frontmatter is present
    final frontmatterDoc = FrontmatterEditorHelper.parse(_contentController.text);
    if (frontmatterDoc.hasFrontmatter) {
      final updatedContent = FrontmatterEditorHelper.updateTitle(
        documentText: _contentController.text,
        newTitle: currentTitle,
      );
      if (updatedContent != _contentController.text) {
        _contentController.text = updatedContent;
        try {
          ref
              .read(editorProviderFamily(_editorParams).notifier)
              .updateContent(updatedContent);
        } catch (_) {}
      }
    }

    try {
      ref
          .read(editorProviderFamily(_editorParams).notifier)
          .updateTitle(currentTitle);
    } catch (_) {}

    if (_titleFocusNode.hasFocus) {
      _typewriterCoordinator.onTypingActivity(
        activeFocusNode: _titleFocusNode,
      );
    }
  }

  void _onContentChanged() {
    if (!mounted || _isDeactivated) return;
    final newContent = _contentController.text;
    final isContentChanged = newContent != _lastContentText;
    _lastContentText = newContent;

    if (!isContentChanged) {
      // Caret position or selection range changed without textual edits.
      // Do not record undo/redo history or trigger typewriter auto-scrolling.
      return;
    }

    _undoRedoManager.registerEdit(_contentController.value);

    try {
      ref
          .read(editorProviderFamily(_editorParams).notifier)
          .updateContent(newContent);
    } catch (_) {}

    // If user has not manually set a custom title, automatically fill title field from 1st line
    if (!_isTitleManuallySet) {
      final autoTitle = Note.deriveTitle(newContent);
      if (_titleController.text != autoTitle) {
        _lastAutoDerivedTitle = autoTitle;
        _titleController.text = autoTitle;
        try {
          ref
              .read(editorProviderFamily(_editorParams).notifier)
              .updateTitle(autoTitle);
        } catch (_) {}
      }
    }

    if (_isSearchVisible && _searchQueryController.text.isNotEmpty) {
      _recalculateMatches(_searchQueryController.text);
    }

    _checkAutocompleteTrigger();
    _typewriterCoordinator.onTypingActivity(
      activeFocusNode: _activeTargetFocusNode ?? _contentFocusNode,
    );
  }

  /// Link previews — "bake on open" (only when Smart web links is ON).
  ///
  /// Scans the current note for lone-line web URLs with no baked preview yet,
  /// fetches/stores each off the main thread, and writes the result back
  /// through [updateContent] so the note is marked dirty and re-synced like any
  /// other edit. Rendering is never blocked: the plain link shows until the
  /// card data lands, then the surface rebuilds with the card. A failed/offline
  /// fetch leaves the note untouched and is retried on a later open.
  Future<void> _maybeBakeLinkPreviews() async {
    if (!mounted || _isDeactivated) return;
    if (!ref.read(smartWebLinksProvider)) return;
    if (ref.read(editorProviderFamily(_editorParams)).note.importSources.isNotEmpty) return;
    // Super Editor promotes unbaked lone links into LinkPreviewNodes with
    // live skeleton loading animations and failure diagnostics in-situ.
    if (_isSuperEditor) return;

    final LinkPreviewBaker baker;
    try {
      baker = ref.read(linkPreviewBakerProvider);
    } catch (_) {
      return;
    }

    final source = _contentController.text;
    if (baker.findUnbakedLoneLineUrls(source).isEmpty) return;

    String baked;
    try {
      baked = await baker.bakeMarkdown(source, noteId: widget.note.id);
    } catch (_) {
      return;
    }

    // Bail if nothing changed, or the user edited the content while we fetched
    // (match against the snapshot, never a raw offset).
    if (!mounted || _isDeactivated) return;
    if (baked == source || _contentController.text != source) return;

    setState(() {
      _contentController.text = baked;
    });
    try {
      ref
          .read(editorProviderFamily(_editorParams).notifier)
          .updateContent(baked);
    } catch (_) {}
  }

  NoteLinkInlineOverlayController? _inlineAutocompleteController;
  TagInlineOverlayController? _tagAutocompleteController;
  SlashCommandOverlayController? _slashCommandOverlayController;

  bool get _isWysiwyg {
    if (_richDocumentController == null) return false;
    final editorState = ref.read(editorProviderFamily(_editorParams));
    final globalEditingStyle = ref.read(editorEditingStyleProvider);
    return editorState.effectiveEditingStyle(globalEditingStyle) == EditorEditingStyle.wysiwyg;
  }

  bool get _isSuperEditor {
    final editorState = ref.read(editorProviderFamily(_editorParams));
    final globalEditingStyle = ref.read(editorEditingStyleProvider);
    return editorState.effectiveEditingStyle(globalEditingStyle) == EditorEditingStyle.superEditor;
  }

  void _checkAutocompleteTrigger() {
    final targetController = _activeTargetController ?? _contentController;
    final targetFocusNode = _activeTargetFocusNode ?? _contentFocusNode;

    // 1. Check for Note Link Autocomplete Trigger (`[[query`)
    final noteTrigger = NoteLinkAutocompleteTrigger.detect(targetController.value);
    if (noteTrigger != null) {
      _tagAutocompleteController?.hide();
      _slashCommandOverlayController?.hide();
      _inlineAutocompleteController ??= NoteLinkInlineOverlayController(
        context: context,
        searchService: ref.read(noteLinkSearchServiceProvider),
        currentNoteId: widget.note.id,
        onSelectNote: (item, replaceStart, replaceEnd) =>
            _onAutocompleteSelectNote(item, replaceStart, replaceEnd, targetController, targetFocusNode),
        onCreateNote: (title, replaceStart, replaceEnd) =>
            _onAutocompleteCreateNote(title, replaceStart, replaceEnd, targetController, targetFocusNode),
      );

      final caretRect = _getCaretRect(noteTrigger.triggerStart, targetFocusNode, targetController);
      _inlineAutocompleteController!.showOrUpdate(
        query: noteTrigger.query,
        triggerStart: noteTrigger.triggerStart,
        queryEnd: noteTrigger.queryEnd,
        caretRect: caretRect,
      );
      return;
    } else {
      _inlineAutocompleteController?.hide();
    }

    // 2. Check for Tag Autocomplete Trigger (`#query`)
    final tagTrigger = TagAutocompleteTrigger.detect(targetController.value);
    if (tagTrigger != null) {
      _inlineAutocompleteController?.hide();
      _slashCommandOverlayController?.hide();
      _tagAutocompleteController ??= TagInlineOverlayController(
        context: context,
        searchService: const TagSearchService(),
        onSelectTag: (tag, replaceStart, replaceEnd) =>
            _onAutocompleteSelectTag(tag, replaceStart, replaceEnd, targetController, targetFocusNode),
      );

      final existingTags = ref.read(allTagsProvider).valueOrNull ?? const [];
      final caretRect = _getCaretRect(tagTrigger.triggerStart, targetFocusNode, targetController);
      _tagAutocompleteController!.showOrUpdate(
        query: tagTrigger.query,
        triggerStart: tagTrigger.triggerStart,
        queryEnd: tagTrigger.queryEnd,
        caretRect: caretRect,
        existingTags: existingTags,
        currentNoteContent: _contentController.text,
      );
      return;
    } else {
      _tagAutocompleteController?.hide();
    }

    // 3. Check for Slash Command Trigger (`/query`)
    final slashTrigger = SlashCommandTrigger.detect(targetController.value);
    if (slashTrigger != null) {
      _inlineAutocompleteController?.hide();
      _tagAutocompleteController?.hide();
      _slashCommandOverlayController ??= SlashCommandOverlayController(
        context: context,
        onSelectCommand: (cmd, replaceStart, replaceEnd) =>
            _onExecuteSlashCommand(cmd, replaceStart, replaceEnd, targetController, targetFocusNode),
      );

      final caretRect = _getCaretRect(slashTrigger.triggerStart, targetFocusNode, targetController);
      _slashCommandOverlayController!.showOrUpdate(
        query: slashTrigger.query,
        triggerStart: slashTrigger.triggerStart,
        queryEnd: slashTrigger.queryEnd,
        caretRect: caretRect,
      );
      return;
    } else {
      _slashCommandOverlayController?.hide();
    }
  }

  void _onExecuteSlashCommand(
    SlashCommandItem command,
    int replaceStart,
    int replaceEnd,
    TextEditingController targetController,
    FocusNode targetFocusNode,
  ) {
    final text = targetController.text;
    final prefix = text.substring(0, replaceStart);
    final suffix = text.substring(replaceEnd);
    final clearedText = prefix + suffix;
    targetController.value = TextEditingValue(
      text: clearedText,
      selection: TextSelection.collapsed(offset: replaceStart),
    );
    if (targetController != _contentController) {
      _undoRedoManager.pushAtomicEdit(_contentController.value);
    } else {
      _undoRedoManager.pushAtomicEdit(targetController.value);
    }

    switch (command.type) {
      case SlashCommandType.h1:
        _setHeadingLevel(1);
        break;
      case SlashCommandType.h2:
        _setHeadingLevel(2);
        break;
      case SlashCommandType.h3:
        _setHeadingLevel(3);
        break;
      case SlashCommandType.h4:
        _setHeadingLevel(4);
        break;
      case SlashCommandType.h5:
        _setHeadingLevel(5);
        break;
      case SlashCommandType.h6:
        _setHeadingLevel(6);
        break;
      case SlashCommandType.paragraph:
        _setHeadingLevel(0);
        break;
      case SlashCommandType.todo:
        _toggleChecklist();
        break;
      case SlashCommandType.bullet:
        _toggleBulletList();
        break;
      case SlashCommandType.number:
        _toggleOrderedList();
        break;
      case SlashCommandType.quote:
        _toggleQuote();
        break;
      case SlashCommandType.code:
        _insertCodeBlock();
        break;
      case SlashCommandType.table:
        _handleInsertTable();
        break;
      case SlashCommandType.divider:
        _insertDivider();
        break;
      case SlashCommandType.link:
        _handleLinkPrompt();
        break;
      case SlashCommandType.noteLink:
        _handleNoteLinkPrompt();
        break;
      case SlashCommandType.tag:
        _triggerTagInsertion();
        break;
    }
  }

  void _setHeadingLevel(int level) {
    if (_isSuperEditor) {
      if (level == 0) {
        _superEditorController.convertHeadingToParagraph();
      } else {
        _superEditorController.setHeadingLevel(level);
      }
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else if (_isWysiwyg) {
      if (_richDocumentController != null) {
        if (level == 0) {
          _richDocumentController!.convertHeadingToParagraph();
        } else {
          _richDocumentController!.setHeadingLevel(level);
        }
      }
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else {
      _applyFormattingHelper((val) => MarkdownHelper.setHeadingLevelAt(value: val, level: level));
    }
  }

  void _toggleChecklist() {
    if (_isSuperEditor) {
      _superEditorController.toggleChecklist();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else if (_isWysiwyg) {
      _richDocumentController?.toggleChecklist();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else {
      _applyFormattingFormat(MarkdownFormatter.toggleChecklist);
    }
  }

  void _toggleBulletList() {
    if (_isSuperEditor) {
      _superEditorController.toggleBulletedList();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else if (_isWysiwyg) {
      _richDocumentController?.toggleBulletedList();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else {
      _applyFormattingFormat(MarkdownFormatter.toggleBulletList);
    }
  }

  void _toggleOrderedList() {
    if (_isSuperEditor) {
      _superEditorController.toggleOrderedList();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else if (_isWysiwyg) {
      _richDocumentController?.toggleOrderedList();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else {
      _applyFormattingFormat(MarkdownFormatter.toggleOrderedList);
    }
  }

  void _toggleQuote() {
    if (_isSuperEditor) {
      _superEditorController.toggleQuote();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else if (_isWysiwyg) {
      _richDocumentController?.toggleQuote();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else {
      _applyFormattingHelper((val) => MarkdownHelper.toggleLinePrefix(value: val, prefix: '> '));
    }
  }

  void _insertCodeBlock() {
    if (_isSuperEditor) {
      _superEditorController.insertCodeBlock();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else if (_isWysiwyg && _richDocumentController != null) {
      _richDocumentController!.insertCodeBlock();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else {
      _applyFormattingHelper(MarkdownHelper.insertCodeBlock);
    }
  }

  void _insertMathBlock() {
    if (_isSuperEditor) {
      _superEditorController.insertMathBlock();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else if (_isWysiwyg && _richDocumentController != null) {
      _richDocumentController!.insertMathBlock();
    } else {
      _applyFormattingHelper(MarkdownHelper.insertMathBlock);
    }
  }

  void _insertDivider() {
    if (_isSuperEditor) {
      _superEditorController.insertHorizontalRule();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else if (_isWysiwyg) {
      _richDocumentController?.insertHorizontalRule();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else {
      _applyFormattingHelper(MarkdownHelper.insertHorizontalRule);
    }
  }

  void _toggleBold() {
    if (_isSuperEditor) {
      _superEditorController.toggleBold();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else if (_isWysiwyg) {
      _richDocumentController?.toggleBold();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else {
      _applyFormattingFormat(MarkdownFormatter.toggleBold);
    }
  }

  void _toggleItalic() {
    if (_isSuperEditor) {
      _superEditorController.toggleItalic();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else if (_isWysiwyg) {
      _richDocumentController?.toggleItalic();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else {
      _applyFormattingFormat(MarkdownFormatter.toggleItalic);
    }
  }

  void _toggleStrikethrough() {
    if (_isSuperEditor) {
      _superEditorController.toggleStrike();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else if (_isWysiwyg) {
      _richDocumentController?.toggleStrike();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else {
      _applyFormattingFormat(MarkdownFormatter.toggleStrikethrough);
    }
  }

  void _toggleInlineCode() {
    if (_isSuperEditor) {
      _superEditorController.toggleCode();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else if (_isWysiwyg) {
      _richDocumentController?.toggleCode();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else {
      _applyFormattingFormat(MarkdownFormatter.toggleInlineCode);
    }
  }

  void _toggleHighlight() {
    if (_isSuperEditor) {
      _superEditorController.toggleHighlight();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else if (_isWysiwyg) {
      _richDocumentController?.toggleHighlight();
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) fn.requestFocus();
    } else {
      _applyFormattingFormat(MarkdownFormatter.toggleHighlight);
    }
  }

  void _togglePreviewMode() {
    final editorNotifier = ref.read(editorProviderFamily(_editorParams).notifier);
    editorNotifier.togglePreviewMode();
  }

  void _triggerTagInsertion() {
    final ctrl = _activeTargetController ?? _contentController;
    final fn = _activeTargetFocusNode ?? _contentFocusNode;
    final val = ctrl.value;
    final text = val.text;
    final sel = val.selection;
    final start = sel.isValid ? sel.start : text.length;
    final newText = text.replaceRange(start, start, '#');
    final updated = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: start + 1),
    );
    ctrl.value = updated;
    if (ctrl != _contentController) {
      _undoRedoManager.pushAtomicEdit(_contentController.value);
    } else {
      _undoRedoManager.pushAtomicEdit(updated);
    }
    if (!fn.hasFocus) {
      fn.requestFocus();
    }
  }

  void _applyFormattingFormat(TextEditingValue Function({required TextEditingValue value}) action) {
    final ctrl = _activeTargetController ?? _contentController;
    final fn = _activeTargetFocusNode ?? _contentFocusNode;
    final updated = action(value: ctrl.value);
    ctrl.value = updated;
    _undoRedoManager.pushAtomicEdit(ctrl == _contentController ? updated : _contentController.value);
    if (!fn.hasFocus) {
      fn.requestFocus();
    }
  }

  void _applyFormattingHelper(TextEditingValue Function(TextEditingValue) action) {
    final ctrl = _activeTargetController ?? _contentController;
    final fn = _activeTargetFocusNode ?? _contentFocusNode;
    final updated = action(ctrl.value);
    ctrl.value = updated;
    _undoRedoManager.pushAtomicEdit(ctrl == _contentController ? updated : _contentController.value);
    if (!fn.hasFocus) {
      fn.requestFocus();
    }
  }

  Future<void> _handleLinkPrompt() async {
    // Feature 2 — Edit Link in place. When the caret/selection sits inside an
    // existing hyperlink on a rich surface, open the dialog in edit mode
    // prefilled with the link's URL and text, and apply the result over the
    // existing link's range (edit / revert / remove) instead of inserting a new
    // one. Plain-markdown mode keeps the original insert-only behaviour.
    if (_isSuperEditor) {
      final existing = _superEditorController.linkAtSelection();
      if (existing != null) {
        final result = await LinkPromptDialog.show(
          context,
          initialTitle: existing.text,
          initialUrl: existing.url,
          isEditing: true,
        );
        if (result == null) return;
        if (result.url.isEmpty) {
          _superEditorController.removeLinkInRange(existing.range);
        } else {
          _superEditorController.replaceLinkContent(
            existing.range,
            url: result.url,
            displayText: result.title.isNotEmpty ? result.title : result.url,
          );
        }
        return;
      }
    } else if (_isWysiwyg && _richDocumentController != null) {
      final existing = _richDocumentController!.linkAtCaret;
      if (existing != null) {
        final result = await LinkPromptDialog.show(
          context,
          initialTitle: existing.title,
          initialUrl: existing.url,
          isEditing: true,
        );
        if (result == null) return;
        if (result.url.isEmpty) {
          _richDocumentController!.editLinkAtCaret(url: '');
        } else {
          _richDocumentController!.editLinkAtCaret(
            url: result.url,
            title: result.title.isNotEmpty ? result.title : result.url,
          );
        }
        return;
      }
    }

    // Insert path (no existing link under the caret).
    final targetController = _activeTargetController ?? _contentController;
    final targetFocusNode = _activeTargetFocusNode ?? _contentFocusNode;
    final selection = targetController.selection;
    final text = targetController.text;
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
      if (_isSuperEditor) {
        _superEditorController.applyLink(url: result.url, title: result.title);
        return;
      }
      if (_isWysiwyg && _richDocumentController != null) {
        _richDocumentController!.applyLink(url: result.url, title: result.title);
        return;
      }
      final updated = MarkdownFormatter.createLink(
        value: targetController.value,
        url: result.url,
        title: result.title,
      );
      targetController.value = updated;
      if (targetController != _contentController) {
        _undoRedoManager.pushAtomicEdit(_contentController.value);
      } else {
        _undoRedoManager.pushAtomicEdit(updated);
      }
      if (!targetFocusNode.hasFocus) {
        targetFocusNode.requestFocus();
      }
    }
  }

  Rect _getCaretRect(int offset, FocusNode targetFocusNode, TextEditingController targetController) {
    final ctx = targetFocusNode.context ?? _contentFocusNode.context;
    if (ctx != null) {
      final renderObject = ctx.findRenderObject();
      final renderEditable = _findRenderEditable(renderObject);
      if (renderEditable != null) {
        final endpoints = renderEditable.getEndpointsForSelection(
          TextSelection.collapsed(offset: offset.clamp(0, targetController.text.length)),
        );
        if (endpoints.isNotEmpty) {
          final globalPoint = renderEditable.localToGlobal(endpoints.first.point);
          return Rect.fromLTWH(globalPoint.dx, globalPoint.dy, 2.0, renderEditable.preferredLineHeight);
        }
      }
      if (renderObject is RenderBox && renderObject.hasSize) {
        final global = renderObject.localToGlobal(Offset.zero);
        return Rect.fromLTWH(global.dx, global.dy + 40, 2.0, 24.0);
      }
    }
    return const Rect.fromLTWH(40.0, 200.0, 2.0, 24.0);
  }

  RenderEditable? _findRenderEditable(RenderObject? ro) {
    if (ro is RenderEditable) return ro;
    RenderEditable? found;
    ro?.visitChildren((child) {
      found ??= _findRenderEditable(child);
    });
    return found;
  }

  void _onAutocompleteSelectNote(
    NoteLinkSearchResultItem item,
    int replaceStart,
    int replaceEnd,
    TextEditingController targetController,
    FocusNode targetFocusNode,
  ) {
    if (_isWysiwyg) {
      if (_richDocumentController != null) {
        final linkMd = '[${item.title}](qp://note/${item.id})';
        final text = targetController.text;
        final start = replaceStart.clamp(0, text.length);
        final end = replaceEnd.clamp(0, text.length);
        final newText = text.replaceRange(start, end, linkMd);
        final targetOffset = start + linkMd.length;
        targetController.value = TextEditingValue(
          text: newText,
          selection: TextSelection.collapsed(offset: targetOffset),
        );
        _inlineAutocompleteController?.hide();
        if (!targetFocusNode.hasFocus) {
          targetFocusNode.requestFocus();
        }
        return;
      }
    }

    final updated = MarkdownFormatter.insertNoteLink(
      value: _contentController.value,
      noteId: item.id,
      targetTitle: item.title,
      replaceStart: replaceStart,
      replaceEnd: replaceEnd,
    );
    _contentController.value = updated;
    _undoRedoManager.pushAtomicEdit(_contentController.value);
    _onContentChanged();
    if (!_contentFocusNode.hasFocus) {
      _contentFocusNode.requestFocus();
    }
  }

  Future<void> _onAutocompleteCreateNote(
    String title,
    int replaceStart,
    int replaceEnd,
    TextEditingController targetController,
    FocusNode targetFocusNode,
  ) async {
    final notesRepo = ref.read(notesRepositoryProvider);
    final newNoteId = const Uuid().v4();
    final newNote = Note(
      id: newNoteId,
      title: title,
      content: '',
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );
    await notesRepo.saveNote(newNote);

    if (_isWysiwyg) {
      if (_richDocumentController != null) {
        final linkMd = '[$title](qp://note/$newNoteId)';
        final text = targetController.text;
        final start = replaceStart.clamp(0, text.length);
        final end = replaceEnd.clamp(0, text.length);
        final newText = text.replaceRange(start, end, linkMd);
        final targetOffset = start + linkMd.length;
        targetController.value = TextEditingValue(
          text: newText,
          selection: TextSelection.collapsed(offset: targetOffset),
        );
        _inlineAutocompleteController?.hide();
        if (mounted) {
          await Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => EditorScreen(note: newNote),
            ),
          );
        }
        return;
      }
    }

    final updated = MarkdownFormatter.insertNoteLink(
      value: _contentController.value,
      noteId: newNoteId,
      targetTitle: title,
      replaceStart: replaceStart,
      replaceEnd: replaceEnd,
    );
    _contentController.value = updated;
    _undoRedoManager.pushAtomicEdit(_contentController.value);
    _onContentChanged();

    if (mounted) {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => EditorScreen(note: newNote),
        ),
      );
    }
  }

  void _onAutocompleteSelectTag(
    Tag tag,
    int replaceStart,
    int replaceEnd,
    TextEditingController targetController,
    FocusNode targetFocusNode,
  ) {
    if (_isWysiwyg) {
      if (_richDocumentController != null) {
        final text = targetController.text;
        final start = replaceStart.clamp(0, text.length);
        final end = replaceEnd.clamp(0, text.length);
        final hasTrailingSpace = end < text.length && text[end] == ' ';
        final replacement = hasTrailingSpace ? '#${tag.name}' : '#${tag.name} ';
        final newText = text.replaceRange(start, end, replacement);
        final targetOffset = start + replacement.length;
        targetController.value = TextEditingValue(
          text: newText,
          selection: TextSelection.collapsed(offset: targetOffset),
        );
        _tagAutocompleteController?.hide();
        if (!targetFocusNode.hasFocus) {
          targetFocusNode.requestFocus();
        }
        return;
      }
    }

    // Markdown mode
    final text = _contentController.text;
    final start = replaceStart.clamp(0, text.length);
    final end = replaceEnd.clamp(start, text.length);
    final hasTrailingSpace = end < text.length && text[end] == ' ';
    final replacement = hasTrailingSpace ? '#${tag.name}' : '#${tag.name} ';

    final newText = text.replaceRange(start, end, replacement);
    final newCursor = start + replacement.length;

    _contentController.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: newCursor),
    );
    _undoRedoManager.pushAtomicEdit(_contentController.value);
    _onContentChanged();
    if (!_contentFocusNode.hasFocus) {
      _contentFocusNode.requestFocus();
    }
  }

  void _handleNoteLinkPrompt() {
    final targetCtrl = _activeTargetController ?? _contentController;
    final targetFn = _activeTargetFocusNode ?? _contentFocusNode;

    if (!targetFn.hasFocus) {
      targetFn.requestFocus();
    }

    final sel = targetCtrl.selection;
    if (sel.isValid && !sel.isCollapsed) {
      final start = min(sel.start, sel.end);
      final end = max(sel.start, sel.end);
      final selectedText = targetCtrl.text.substring(start, end);
      final newText = targetCtrl.text.replaceRange(start, end, '[[$selectedText');
      targetCtrl.value = TextEditingValue(
        text: newText,
        selection: TextSelection.collapsed(offset: start + 2 + selectedText.length),
      );
    } else {
      final offset = sel.isValid ? sel.baseOffset : targetCtrl.text.length;
      final newText = targetCtrl.text.replaceRange(offset, offset, '[[');
      targetCtrl.value = TextEditingValue(
        text: newText,
        selection: TextSelection.collapsed(offset: offset + 2),
      );
    }
    // Visual text edits already commit through the rich field. Its autosave
    // publishes canonical JSON; the source buffer can still contain older text.
    if (!_isWysiwyg) _onContentChanged();
  }



  void _openSearch({bool withReplace = false}) {
    HapticFeedback.lightImpact();
    setState(() {
      _isSearchVisible = true;
      if (withReplace) _showReplace = true;
    });
    _searchAnimationController.forward();

    final searchTarget =
        _isWysiwyg ? _activeTargetController : _contentController;
    final selection = searchTarget?.selection;
    if (searchTarget != null && selection != null &&
        selection.isValid && !selection.isCollapsed) {
      final selected = searchTarget.text
          .substring(selection.start, selection.end)
          .trim();
      if (selected.isNotEmpty && !selected.contains('\n')) {
        _searchQueryController.text = selected;
        _searchQueryController.selection = TextSelection(
          baseOffset: 0,
          extentOffset: selected.length,
        );
      }
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _searchQueryFocusNode.requestFocus();
      }
    });
  }

  void _closeSearch() {
    if (_searchQueryFocusNode.hasFocus) {
      _searchQueryFocusNode.unfocus();
    }
    if (_replaceQueryFocusNode.hasFocus) {
      _replaceQueryFocusNode.unfocus();
    }
    _searchQueryController.clear();
    _replaceQueryController.clear();
    _searchMatches.clear();
    _currentMatchIndex = 0;
    _contentController.setSearchHighlight(query: null, activeRange: null);

    _searchAnimationController.reverse().then((_) {
      if (mounted) {
        setState(() {
          _isSearchVisible = false;
          _showReplace = false;
        });
      }
    });
  }

  void _onSearchQueryChanged() {
    final query = _searchQueryController.text;
    _recalculateMatches(query);
  }

  RichDocumentController? get _visualSearchController =>
      _isWysiwyg ? _richDocumentController : null;

  Iterable<TextRange> _findMatches(String query) {
    if (query.isEmpty) return const [];
    final rich = _visualSearchController;
    if (rich != null) return rich.findText(query);
    final text = _contentController.text;
    if (RichDocument.isJson(text)) return const [];
    return RegExp(RegExp.escape(query), caseSensitive: false)
        .allMatches(text)
        .map((match) => TextRange(start: match.start, end: match.end));
  }

  void _recalculateMatches(String query) {
    final matches = _findMatches(query).take(1000).toList();

    var newIndex = _currentMatchIndex;
    if (matches.isEmpty) {
      newIndex = 0;
    } else if (newIndex >= matches.length) {
      newIndex = 0;
    }

    setState(() {
      _searchMatches = matches;
      _currentMatchIndex = newIndex;
    });

    _showSearchMatch();
  }

  void _goToNextMatch() {
    if (_searchMatches.isEmpty) return;
    final nextIdx = (_currentMatchIndex + 1) % _searchMatches.length;
    setState(() {
      _currentMatchIndex = nextIdx;
    });
    _showSearchMatch();
  }

  void _goToPreviousMatch() {
    if (_searchMatches.isEmpty) return;
    final prevIdx =
        (_currentMatchIndex - 1 + _searchMatches.length) % _searchMatches.length;
    setState(() {
      _currentMatchIndex = prevIdx;
    });
    _showSearchMatch();
  }

  void _showSearchMatch() {
    if (_visualSearchController != null) return;
    final activeRange =
        _searchMatches.isEmpty ? null : _searchMatches[_currentMatchIndex];
    _contentController.setSearchHighlight(
      query: activeRange == null ? null : _searchQueryController.text,
      activeRange: activeRange,
    );
    if (activeRange != null) _scrollToMatch(activeRange);
  }

  void _scrollToMatch(TextRange range) {
    if (!_scrollController.hasClients) return;
    final text = _contentController.text;
    if (range.start < 0 || range.start > text.length) return;

    final textBefore = text.substring(0, range.start);
    final lineCount = '\n'.allMatches(textBefore).length;
    final typography = ref.read(typographySettingsProvider);
    final estimatedLineHeight =
        typography.fontSize * typography.lineHeight + 4.0;
    final targetOffset = (lineCount * estimatedLineHeight + 40.0).clamp(
      0.0,
      _scrollController.position.maxScrollExtent,
    );

    _scrollController.animateTo(
      targetOffset,
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeInOut,
    );
  }

  void _replaceActiveMatch() {
    final editorState = ref.read(editorProviderFamily(_editorParams));
    if (editorState.isReadOnly) return;
    final match = _findMatches(_searchQueryController.text)
        .elementAtOrNull(_currentMatchIndex);
    if (match == null) return;
    final replaceText = _replaceQueryController.text;
    final rich = _visualSearchController;
    if (rich != null) {
      rich.replaceTextMatches([match], replaceText);
      _recalculateMatches(_searchQueryController.text);
      return;
    }

    final newText = _contentController.text
        .replaceRange(match.start, match.end, replaceText);
    _contentController.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(
        offset: match.start + replaceText.length,
      ),
    );
    _onContentChanged();
    _recalculateMatches(_searchQueryController.text);
  }

  void _replaceAllMatches() {
    final editorState = ref.read(editorProviderFamily(_editorParams));
    if (editorState.isReadOnly) return;
    final query = _searchQueryController.text;
    if (query.isEmpty) return;

    final matches = _findMatches(query).toList();
    final count = matches.length;
    if (count == 0) return;

    final replaceText = _replaceQueryController.text;
    final rich = _visualSearchController;
    if (rich != null) {
      rich.replaceTextMatches(matches, replaceText);
    } else {
      final pattern = RegExp(RegExp.escape(query), caseSensitive: false);
      _contentController.value = TextEditingValue(
        text: _contentController.text.replaceAll(pattern, replaceText),
        selection: const TextSelection.collapsed(offset: 0),
      );
    }
    _recalculateMatches(query);

    if (mounted) {
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Replaced $count occurrences'),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  @override
  void didHaveMemoryPressure() {
    super.didHaveMemoryPressure();
    try {
      ref.read(speechRecognitionServiceProvider).releaseEngine();
    } catch (_) {}
  }

  @override
  void dispose() {
    _workspaceCommands.routeExits.remove(_commandRoute);
    _emailBridge.detach();
    _taskBridge.detach();
    _taskHighlightTimer?.cancel();
    try {
      ref.read(speechRecognitionServiceProvider).releaseEngine();
      ref.read(audioPlaybackServiceProvider).stop();
      final audioRecService = ref.read(audioJournalRecordingServiceProvider);
      if (audioRecService.session.isActive) {
        audioRecService.cancelRecording();
      }
    } catch (_) {}
    WidgetsBinding.instance.removeObserver(this);
    _searchQueryController.removeListener(_onSearchQueryChanged);
    _searchQueryController.dispose();
    _searchQueryFocusNode.dispose();
    _replaceQueryController.dispose();
    _replaceQueryFocusNode.dispose();
    _titleController.removeListener(_onTitleChanged);
    _contentController.removeListener(_onContentChanged);
    _titleFocusNode.removeListener(_onFocusChanged);
    _contentFocusNode.removeListener(_onFocusChanged);
    _titleController.dispose();
    _contentController.dispose();
    _titleFocusNode.dispose();
    _contentFocusNode.dispose();
    _scrollController.dispose();
    _searchAnimationController.dispose();
    _undoRedoManager.dispose();
    _superEditorController.dispose();
    _inlineAutocompleteController?.dispose();
    _inlineAutocompleteController = null;
    _tagAutocompleteController?.dispose();
    _tagAutocompleteController = null;
    _slashCommandOverlayController?.dispose();
    _slashCommandOverlayController = null;
    super.dispose();
  }


  @override
  Widget build(BuildContext context) {
    final route = ModalRoute.of(context);
    if (widget.onClose == null) {
      _commandRoute = route;
      if (_commandRoute != null) {
        _workspaceCommands.routeExits[_commandRoute!] = _requestExit;
      }
    }

    ref.watch(allTagsProvider);
    final editorState = ref.watch(editorProviderFamily(_editorParams));
    ref.listen(editorProviderFamily(_editorParams),(previous,next) => _taskBridge.setReadOnly(next.isReadOnly || !next.isUnlocked || next.activePassword != null));
    final editorNotifier =
        ref.read(editorProviderFamily(_editorParams).notifier);
    final colors = context.appColors;
    final typography = ref.watch(typographySettingsProvider);
    final globalEditingStyle = ref.watch(editorEditingStyleProvider);
    final defaultSettings = ref.watch(defaultSettingsProvider);
    final effectiveEditingStyle = editorState.effectiveEditingStyle(globalEditingStyle);
    final isWysiwyg = effectiveEditingStyle == EditorEditingStyle.wysiwyg;
    final isSuperEditor = effectiveEditingStyle == EditorEditingStyle.superEditor;
    // Super Editor installs its hardware key handler on the shared focus node.
    // TextField inherits that handler unless we restore ours before it attaches.
    if (!isSuperEditor) {
      _contentFocusNode.onKeyEvent = _handleEditorKeyEvent;
    }
    // Both the visual (WYSIWYG) and Super Editor surfaces render the editable
    // frontmatter Properties card above the body. Markdown source mode keeps the
    // raw frontmatter inline and never shows the card.
    final showsPropertiesSection = isWysiwyg || isSuperEditor;
    final note = editorState.note;
    final contentText = _contentController.text.isNotEmpty ? _contentController.text : note.content;
    final frontmatterDoc = showsPropertiesSection
        ? FrontmatterEditorHelper.parse(contentText)
        : FrontmatterDocument.empty;

    _contentController.styles = MarkdownStyles.fromColors(
      colors,
      typography: typography,
    );

    // A popup above the editor must not make the editor itself gain a Back
    // button when route-dependent command registration triggers a rebuild.
    final canPop = route?.canPop ?? false;
    final isTablet = MediaQuery.of(context).size.width >= 768;
    final isDesktop = PlatformLayoutHelper.isDesktopEditor(context);
    final isNavSidebarVisible = ref.watch(isNavSidebarVisibleProvider);
    final isNoteListVisible = ref.watch(isNoteListVisibleProvider);
    final isTabletEditor = isTablet && widget.onClose != null;
    final showSidebarRestore =
        isTabletEditor && (!isNavSidebarVisible || !isNoteListVisible);

    // If note is encrypted and locked in this session, present the Unlock View
    if (!editorState.isUnlocked) {
      return Scaffold(
        backgroundColor: colors.background,
        appBar: AppBar(
          backgroundColor: colors.background,
          elevation: 0,
          leading: canPop
              ? QuietIconButton(
                  icon: Icons.arrow_back_rounded,
                  tooltip: 'Back',
                  onPressed: () => Navigator.of(context).pop(),
                )
              : null,
          title: Text(
            editorState.note.displayTitle,
            style: AppTypography.title.copyWith(
              color: colors.textPrimary,
              fontSize: 20,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        body: SafeArea(
          child: PasswordUnlockView(
            title: editorState.note.displayTitle,
            hint: editorState.activePasswordHint,
            onUnlock: (password) async {
              final success =
                  await editorNotifier.unlockWithPassword(password);
              if (success && mounted) {
                final unlockedNote =
                    ref.read(editorProviderFamily(_editorParams)).note;
                _titleController.text = unlockedNote.title;
                _contentController.text = unlockedNote.content;
              }
              return success;
            },
          ),
        ),
      );
    }

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyZ, control: true): _undo,
        const SingleActivator(LogicalKeyboardKey.keyZ, meta: true): _undo,
        const SingleActivator(LogicalKeyboardKey.keyZ, control: true, shift: true): _redo,
        const SingleActivator(LogicalKeyboardKey.keyZ, meta: true, shift: true): _redo,
        const SingleActivator(LogicalKeyboardKey.keyY, control: true): _redo,
        const SingleActivator(LogicalKeyboardKey.keyY, meta: true): _redo,
        const SingleActivator(LogicalKeyboardKey.keyF, control: true): () => _openSearch(withReplace: false),
        const SingleActivator(LogicalKeyboardKey.keyF, meta: true): () => _openSearch(withReplace: false),
        const SingleActivator(LogicalKeyboardKey.keyH, control: true): () => _openSearch(withReplace: true),
        const SingleActivator(LogicalKeyboardKey.keyH, meta: true): () => _openSearch(withReplace: true),
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (_slashCommandOverlayController?.isOpen == true) {
            _slashCommandOverlayController!.hide();
            return;
          }
          if (_tagAutocompleteController?.isOpen == true) {
            _tagAutocompleteController!.hide();
            return;
          }
          if (_inlineAutocompleteController?.isOpen == true) {
            _inlineAutocompleteController!.hide();
            return;
          }
          if (_isSearchVisible) _closeSearch();
        },

        // Preview Mode Toggle (Ctrl+E / Ctrl+Shift+P)
        const SingleActivator(LogicalKeyboardKey.keyE, control: true): _togglePreviewMode,
        const SingleActivator(LogicalKeyboardKey.keyE, meta: true): _togglePreviewMode,
        const SingleActivator(LogicalKeyboardKey.keyP, control: true, shift: true): _togglePreviewMode,
        const SingleActivator(LogicalKeyboardKey.keyP, meta: true, shift: true): _togglePreviewMode,

        // Headings (Ctrl+Alt+1..6, Ctrl+Alt+0)
        const SingleActivator(LogicalKeyboardKey.digit1, control: true, alt: true): () => _setHeadingLevel(1),
        const SingleActivator(LogicalKeyboardKey.digit1, meta: true, alt: true): () => _setHeadingLevel(1),
        const SingleActivator(LogicalKeyboardKey.digit2, control: true, alt: true): () => _setHeadingLevel(2),
        const SingleActivator(LogicalKeyboardKey.digit2, meta: true, alt: true): () => _setHeadingLevel(2),
        const SingleActivator(LogicalKeyboardKey.digit3, control: true, alt: true): () => _setHeadingLevel(3),
        const SingleActivator(LogicalKeyboardKey.digit3, meta: true, alt: true): () => _setHeadingLevel(3),
        const SingleActivator(LogicalKeyboardKey.digit4, control: true, alt: true): () => _setHeadingLevel(4),
        const SingleActivator(LogicalKeyboardKey.digit4, meta: true, alt: true): () => _setHeadingLevel(4),
        const SingleActivator(LogicalKeyboardKey.digit5, control: true, alt: true): () => _setHeadingLevel(5),
        const SingleActivator(LogicalKeyboardKey.digit5, meta: true, alt: true): () => _setHeadingLevel(5),
        const SingleActivator(LogicalKeyboardKey.digit6, control: true, alt: true): () => _setHeadingLevel(6),
        const SingleActivator(LogicalKeyboardKey.digit6, meta: true, alt: true): () => _setHeadingLevel(6),
        const SingleActivator(LogicalKeyboardKey.digit0, control: true, alt: true): () => _setHeadingLevel(0),
        const SingleActivator(LogicalKeyboardKey.digit0, meta: true, alt: true): () => _setHeadingLevel(0),

        // Lists & Checklists
        const SingleActivator(LogicalKeyboardKey.keyC, control: true, shift: true): _toggleChecklist,
        const SingleActivator(LogicalKeyboardKey.keyC, meta: true, shift: true): _toggleChecklist,
        const SingleActivator(LogicalKeyboardKey.digit8, control: true, shift: true): _toggleBulletList,
        const SingleActivator(LogicalKeyboardKey.digit8, meta: true, shift: true): _toggleBulletList,
        const SingleActivator(LogicalKeyboardKey.keyU, control: true, shift: true): _toggleBulletList,
        const SingleActivator(LogicalKeyboardKey.keyU, meta: true, shift: true): _toggleBulletList,
        const SingleActivator(LogicalKeyboardKey.digit7, control: true, shift: true): _toggleOrderedList,
        const SingleActivator(LogicalKeyboardKey.digit7, meta: true, shift: true): _toggleOrderedList,
        const SingleActivator(LogicalKeyboardKey.keyO, control: true, shift: true): _toggleOrderedList,
        const SingleActivator(LogicalKeyboardKey.keyO, meta: true, shift: true): _toggleOrderedList,

        // Quotes, Dividers & Tables
        const SingleActivator(LogicalKeyboardKey.period, control: true, shift: true): _toggleQuote,
        const SingleActivator(LogicalKeyboardKey.period, meta: true, shift: true): _toggleQuote,
        const SingleActivator(LogicalKeyboardKey.keyQ, control: true, shift: true): _toggleQuote,
        const SingleActivator(LogicalKeyboardKey.keyQ, meta: true, shift: true): _toggleQuote,
        const SingleActivator(LogicalKeyboardKey.minus, control: true, alt: true): _insertDivider,
        const SingleActivator(LogicalKeyboardKey.minus, meta: true, alt: true): _insertDivider,
        const SingleActivator(LogicalKeyboardKey.keyT, control: true, alt: true): _handleInsertTable,
        const SingleActivator(LogicalKeyboardKey.keyT, meta: true, alt: true): _handleInsertTable,

        // Code Block
        const SingleActivator(LogicalKeyboardKey.keyC, control: true, alt: true): _insertCodeBlock,
        const SingleActivator(LogicalKeyboardKey.keyC, meta: true, alt: true): _insertCodeBlock,
        const SingleActivator(LogicalKeyboardKey.keyK, control: true, shift: true): _insertCodeBlock,
        const SingleActivator(LogicalKeyboardKey.keyK, meta: true, shift: true): _insertCodeBlock,

        // Math Formula
        const SingleActivator(LogicalKeyboardKey.keyM, control: true, alt: true): _insertMathBlock,
        const SingleActivator(LogicalKeyboardKey.keyM, meta: true, alt: true): _insertMathBlock,
        const SingleActivator(LogicalKeyboardKey.keyM, control: true, shift: true): _insertMathBlock,
        const SingleActivator(LogicalKeyboardKey.keyM, meta: true, shift: true): _insertMathBlock,

        // Text Styles & Links
        const SingleActivator(LogicalKeyboardKey.keyB, control: true): _toggleBold,
        const SingleActivator(LogicalKeyboardKey.keyB, meta: true): _toggleBold,
        const SingleActivator(LogicalKeyboardKey.keyI, control: true): _toggleItalic,
        const SingleActivator(LogicalKeyboardKey.keyI, meta: true): _toggleItalic,
        const SingleActivator(LogicalKeyboardKey.keyX, control: true, shift: true): _toggleStrikethrough,
        const SingleActivator(LogicalKeyboardKey.keyX, meta: true, shift: true): _toggleStrikethrough,
        const SingleActivator(LogicalKeyboardKey.keyH, control: true, shift: true): _toggleHighlight,
        const SingleActivator(LogicalKeyboardKey.keyH, meta: true, shift: true): _toggleHighlight,
        const SingleActivator(LogicalKeyboardKey.backquote, control: true): _toggleInlineCode,
        const SingleActivator(LogicalKeyboardKey.backquote, meta: true): _toggleInlineCode,
        const SingleActivator(LogicalKeyboardKey.keyK, control: true): _handleLinkPrompt,
        const SingleActivator(LogicalKeyboardKey.keyK, meta: true): _handleLinkPrompt,
        const SingleActivator(LogicalKeyboardKey.keyL, control: true, shift: true): _handleNoteLinkPrompt,
        const SingleActivator(LogicalKeyboardKey.keyL, meta: true, shift: true): _handleNoteLinkPrompt,
        const SingleActivator(LogicalKeyboardKey.keyT, control: true, shift: true): _triggerTagInsertion,
        const SingleActivator(LogicalKeyboardKey.keyT, meta: true, shift: true): _triggerTagInsertion,
        const SingleActivator(LogicalKeyboardKey.keyV, control: true): _handlePaste,
        const SingleActivator(LogicalKeyboardKey.keyV, meta: true): _handlePaste,
      },
      child: PopScope(
        canPop: _allowExit,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _requestExit();
        },
        child: DropTarget(
          onDragEntered: (_) {
            if (!_isDraggingOver) {
              setState(() => _isDraggingOver = true);
            }
          },
          onDragExited: (_) {
            if (_isDraggingOver) {
              setState(() => _isDraggingOver = false);
            }
          },
          onDragDone: (detail) {
            if (_isDraggingOver) {
              setState(() => _isDraggingOver = false);
            }
            _handleDroppedFiles(detail);
          },
          child: Stack(
            children: [
              Scaffold(
          backgroundColor: colors.background,
          appBar: AppBar(
            backgroundColor: colors.background,
            elevation: 0,
            scrolledUnderElevation: 0,
            leadingWidth: showSidebarRestore ? 96.0 : null,
            leading: isTabletEditor
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (showSidebarRestore)
                        QuietIconButton(
                          icon: Icons.view_sidebar_outlined,
                          tooltip: 'Show sidebars',
                          onPressed: () {
                            ref.read(isNavSidebarVisibleProvider.notifier).state =
                                true;
                            ref.read(isNoteListVisibleProvider.notifier).state =
                                true;
                          },
                        ),
                      QuietIconButton(
                        icon: Icons.close_rounded,
                        tooltip: 'Close note',
                        onPressed: _requestExit,
                      ),
                    ],
                  )
                : (canPop
                    ? QuietIconButton(
                        icon: Icons.arrow_back_rounded,
                        tooltip: 'Back',
                        onPressed: _requestExit,
                      )
                    : null),
            actions: [
              if (isTabletEditor)
                QuietIconButton(
                  icon: (!isNavSidebarVisible && !isNoteListVisible)
                      ? Icons.fullscreen_exit_rounded
                      : Icons.fullscreen_rounded,
                  tooltip: (!isNavSidebarVisible && !isNoteListVisible)
                      ? 'Exit focus mode'
                      : 'Focus mode (hide sidebars)',
                  onPressed: () {
                    final currentlyCollapsed =
                        !isNavSidebarVisible && !isNoteListVisible;
                    ref.read(isNavSidebarVisibleProvider.notifier).state =
                        currentlyCollapsed;
                    ref.read(isNoteListVisibleProvider.notifier).state =
                        currentlyCollapsed;
                  },
                ),
              if (editorState.isReadOnly)
                QuietIconButton(
                  icon: Icons.lock_outline_rounded,
                  tooltip: 'Read-only mode (tap to unlock)',
                  onPressed: () {
                    editorNotifier.toggleReadOnly();
                    ScaffoldMessenger.of(context).clearSnackBars();
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Note unlocked for editing'),
                        duration: Duration(seconds: 2),
                      ),
                    );
                  },
                ),
              if (!note.isTrashed)
                QuietIconButton(
                  icon: editorState.isPreviewMode
                      ? Icons.edit_outlined
                      : Icons.remove_red_eye_outlined,
                  tooltip: editorState.isPreviewMode ? 'Edit note' : 'Preview note',
                  onPressed: () {
                    editorNotifier.togglePreviewMode();
                  },
                ),
              QuietIconButton(
                key: _overflowButtonKey,
                icon: Icons.more_horiz_rounded,
                tooltip: 'More options',
                onPressed: () => _showOverflowMenu(context, note, editorNotifier),
              ),
              const SizedBox(width: AppSpacing.sm),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                if (_isSearchVisible || _searchAnimationController.value > 0)
                  SizeTransition(
                    sizeFactor: _searchAnimation,
                    child: FadeTransition(
                    opacity: _searchAnimation,
                    child: SlideTransition(
                      position: _searchSlideAnimation,
                      child: InNoteSearchBar(
                        searchController: _searchQueryController,
                        searchFocusNode: _searchQueryFocusNode,
                        onClose: _closeSearch,
                        onPreviousMatch: _goToPreviousMatch,
                        onNextMatch: _goToNextMatch,
                        matchCount: _searchMatches.length,
                        currentMatchIndex: _currentMatchIndex,
                        showReplace: _showReplace,
                        onToggleReplace: () {
                          setState(() {
                            _showReplace = !_showReplace;
                          });
                          if (_showReplace) {
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (mounted) _replaceQueryFocusNode.requestFocus();
                            });
                          }
                        },
                        replaceController: _replaceQueryController,
                        replaceFocusNode: _replaceQueryFocusNode,
                        onReplace: _replaceActiveMatch,
                        onReplaceAll: _replaceAllMatches,
                        isReadOnly: editorState.isReadOnly,
                      ),
                    ),
                  ),
                ),
                // Top-docked formatting toolbar or speech recording bar (desktop mode)
                if (isDesktop)
                  _buildToolbarOrSpeechBar(isTopDocked: true),
                if (widget.showFirstNoteTips &&
                    !editorState.isPreviewMode &&
                    !editorState.isReadOnly &&
                    !_firstNoteTipsDismissed)
                  FirstNoteTipsCard(
                    onDismiss: () {
                      setState(() {
                        _firstNoteTipsDismissed = true;
                      });
                    },
                  ),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: PullDownSearchReveal(
                          enabled: defaultSettings.swipeToSearchEditor,
                          hintText: 'Find in note',
                    onOpenSearch: () {
                      if (!_isSearchVisible) {
                        _openSearch();
                      }
                    },
                    child: IntelligentHeadingScrollbar(
                      scrollController: _scrollController,
                      contentController: _contentController,
                      titleController: _titleController,
                      markdownData: _contentController.text.isNotEmpty
                          ? _contentController.text
                          : note.content,
                      title: _titleController.text.isNotEmpty
                          ? _titleController.text
                          : note.title,
                      child: GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onTap: () {
                          if (!editorState.isPreviewMode && !editorState.isReadOnly) {
                            if (!_contentFocusNode.hasFocus && !_titleFocusNode.hasFocus) {
                              if (_titleController.text.isEmpty && _contentController.text.isEmpty) {
                                _titleFocusNode.requestFocus();
                              } else {
                                _contentFocusNode.requestFocus();
                              }
                            }
                          }
                        },
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            final bottomScrollPadding = isDesktop ? 120.0 : 280.0;

                            return editorState.isPreviewMode
                                ? QuietMarkdownPreview(
                                    markdownData: _contentController.text.isNotEmpty
                                        ? _contentController.text
                                        : note.content,
                                    noteId: note.id,
                                    title: _titleController.text.isNotEmpty
                                        ? _titleController.text
                                        : note.title,
                                    tags: note.tags,
                                    onAddTag: editorNotifier.addTag,
                                    onRemoveTag: _onRemoveTag,
                                    scrollController: _scrollController,
                                    searchQuery: _isSearchVisible
                                        ? _searchQueryController.text
                                        : null,
                                    onDocumentRenamed: _updateDocumentMarkdownTitle,
                                    onAttachmentRenamed: _updateAttachmentMarkdownTitle,
                                    onAttachmentDeleted: _removeAttachmentMarkdownRef,
                                    onAttachmentReplaced: _replaceAttachmentMarkdownRef,
                                    onInsertText: _insertExtractedOcrText,
                                    onOpenLinkedNote: widget.onOpenLinkedNote,
                                    onMarkdownChanged: editorState.isReadOnly
                                        ? null
                                        : _onPreviewMarkdownChanged,
                                    showScrollbar: false,
                                  )
                                : DesktopSmoothScroll(
                                    key: _viewportKey,
                                    controller: _scrollController,
                                    child: ScrollConfiguration(
                                      behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
                                      child: SingleChildScrollView(
                                        controller: _scrollController,
                                        physics: PlatformLayoutHelper.isDesktopPlatform
                                            ? const ClampingScrollPhysics(
                                                parent: AlwaysScrollableScrollPhysics(),
                                              )
                                            : const BouncingScrollPhysics(
                                                parent: AlwaysScrollableScrollPhysics(),
                                              ),
                                        child: Align(
                                          alignment: Alignment.topCenter,
                                          child: ConstrainedBox(
                                            constraints: BoxConstraints(
                                              maxWidth: typography.paragraphWidth.maxWidth,
                                            ),
                                            child: Padding(
                                              padding: EdgeInsets.only(
                                                left: AppSpacing.lg + typography.paragraphIndent,
                                                right: AppSpacing.lg,
                                                top: AppSpacing.md,
                                                bottom: AppSpacing.md,
                                              ),
                                              child: Column(
                                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                                children: [
                                                  // Document Title input
                                                  TextField(
                                                    controller: _titleController,
                                                    focusNode: _titleFocusNode,
                                                    readOnly: editorState.isReadOnly,
                                                    textAlign: TextAlign.left,
                                                    cursorColor: colors.accent,
                                    style: FontFamilyHelper.getTextStyle(
                                      fontFamily: FontFamilyHelper.resolveHeadingFontFamily(
                                        typography.headingFontFamily ??
                                            typography.bodyFontFamily,
                                      ),
                                      baseStyle: TextStyle(
                                        fontSize: typography.scaledTitleSize,
                                        fontWeight: FontWeight.w700,
                                        height: typography.lineHeight,
                                        letterSpacing: typography.letterSpacing - 0.5,
                                        color: colors.textPrimary,
                                      ),
                                    ),
                                    decoration: InputDecoration(
                                      hintText: 'Title',
                                      hintStyle: FontFamilyHelper.getTextStyle(
                                        fontFamily: FontFamilyHelper.resolveHeadingFontFamily(
                                          typography.headingFontFamily ??
                                              typography.bodyFontFamily,
                                        ),
                                        baseStyle: TextStyle(
                                          fontSize: typography.scaledTitleSize,
                                          fontWeight: FontWeight.w700,
                                          color: colors.textTertiary.withValues(alpha: 0.4),
                                        ),
                                      ),
                                      border: InputBorder.none,
                                      enabledBorder: InputBorder.none,
                                      focusedBorder: InputBorder.none,
                                      isDense: true,
                                      contentPadding: EdgeInsets.zero,
                                    ),
                                    textCapitalization: TextCapitalization.sentences,
                                    textInputAction: TextInputAction.next,
                                    // The body is the explicit next input; avoid
                                    // default traversal through toolbar controls.
                                    onEditingComplete: _titleController.clearComposing,
                                    onSubmitted: (_) => _focusBodyFromTitle(),
                                  ),
                                  if (isSuperEditor)
                                    Divider(
                                      key: const ValueKey('super-editor-title-divider'),
                                      height: 32,
                                      thickness: 1,
                                      color: colors.divider,
                                    )
                                  else
                                    const SizedBox(height: 20.0),

                                   // Tags bar (displayed seamlessly if tags exist on notes without properties card)
                                   if (note.tags.isNotEmpty && (!showsPropertiesSection || !frontmatterDoc.hasMatchingSectionProperties)) ...[
                                     TagEditorBar(
                                       tags: note.tags,
                                       onAddTag: editorNotifier.addTag,
                                       onAddTags: editorNotifier.addTags,
                                       onRemoveTag: _onRemoveTag,
                                     ),
                                     const SizedBox(height: 12.0),
                                   ],

                                   // Frontmatter Properties Section (WYSIWYG and Super Editor modes when matching frontmatter exists)
                                   if (showsPropertiesSection && frontmatterDoc.hasMatchingSectionProperties) ...[
                                     FrontmatterPropertiesSection(
                                       frontmatter: frontmatterDoc,
                                       rawDocument: contentText,
                                       documentId: note.id,
                                       readDocument: () {
                                         _bodyEditorKey.currentState?.flushPendingChanges();
                                         return _contentController.text;
                                       },
                                       readOnly: editorState.isReadOnly,
                                       isJournal: note.isJournal || frontmatterDoc.isJournal,
                                       onDocumentChanged: (updated) {
                                         _contentController.text = updated;
                                         editorNotifier.updateContent(updated);
                                         final newDoc = FrontmatterEditorHelper.parse(updated);
                                         if (newDoc.title != null && newDoc.title != _titleController.text) {
                                           _titleController.text = newDoc.title!;
                                           editorNotifier.updateTitle(newDoc.title!);
                                         }
                                         if (!listEquals(newDoc.tags, note.tags)) {
                                           editorNotifier.setTags(newDoc.tags);
                                         }
                                       },
                                     ),
                                   ],

                                   // Backfill place nudge (§6.5): inline, dismissible prompt
                                   // shown only for unlocated, unlocked journal entries when the
                                   // master setting is on and the day is not locally suppressed.
                                   // Writes via the SAME onDocumentChanged path as Properties.
                                   if (showsPropertiesSection && !editorState.isReadOnly) ...[
                                     BackfillPlaceNudge(
                                       note: note,
                                       rawDocument: contentText,
                                       isJournal: note.isJournal || frontmatterDoc.isJournal,
                                       onDocumentChanged: (updated) {
                                         _contentController.text = updated;
                                         editorNotifier.updateContent(updated);
                                       },
                                     ),
                                   ],

                                  // Attached web snapshots / documents bar
                                  _buildAttachedResourcesBar(context, colors),

                                  // Body markdown editor
                                  MarkdownEditor(
                                    key: _bodyEditorKey,
                                    controller: _contentController,
                                    focusNode: _contentFocusNode,
                                    editingStyle: effectiveEditingStyle,
                                    allowRemoteLinkPreviews: note.importSources.isEmpty,
                                    stripFrontmatter: showsPropertiesSection && frontmatterDoc.hasFrontmatter,
                                    readOnly: editorState.isReadOnly,
                                    onNoteLinkPrompt: _handleNoteLinkPrompt,
                                    searchQuery: _isSearchVisible
                                        ? _searchQueryController.text
                                        : null,
                                    visualSearchMatches: _isSearchVisible
                                        ? _searchMatches
                                        : const [],
                                    activeVisualSearchIndex: _currentMatchIndex,
                                     onActiveTargetChanged: (ctrl, fn) {
                                       if (mounted && (_activeTargetController != ctrl || _activeTargetFocusNode != fn)) {
                                         setState(() {
                                           _setActiveTarget(ctrl, fn);
                                         });
                                       }
                                     },
                                    onRichControllerChanged: (ctrl) {
                                      if (_richDocumentController == ctrl) return;
                                      _richDocumentController = ctrl;
                                      if (_isSearchVisible) {
                                        WidgetsBinding.instance.addPostFrameCallback((_) {
                                          if (mounted && _isSearchVisible) {
                                            _recalculateMatches(_searchQueryController.text);
                                          }
                                        });
                                        WidgetsBinding.instance.ensureVisualUpdate();
                                      }
                                    },
                                    superController: _superEditorController,
                                    noteId: widget.note.id,
                                    onKeyEvent: _handleEditorKeyEvent,
                                    onPaste: _handlePaste,
                                    onCaretPositionChanged: (pos) {
                                      _typewriterCoordinator.updateCaretPosition(pos);
                                    },
                                  ),

                                  // Audio recordings summary footer if note has recordings
                                  _AudioSummaryFooter(
                                    noteId: widget.note.id,
                                    colors: colors,
                                  ),

                                  // Generous bottom scroll area for comfortable typing above keyboard
                                  GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () {
                                      if (!_contentFocusNode.hasFocus &&
                                          !editorState.isReadOnly) {
                                        _contentFocusNode.requestFocus();
                                      }
                                    },
                                    child: SizedBox(height: bottomScrollPadding),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                    },
                  ),
                ),
                    ),
                  ),
                ),
                      if (PlatformLayoutHelper.isWidescreen(context) &&
                          ref.watch(activeInspectorProvider).isOpen)
                        const EditorInspectorPane(),
                    ],
                  ),
                ),

              // Bottom-docked formatting toolbar or speech recording bar (mobile mode)
              if (!isDesktop)
                _buildToolbarOrSpeechBar(isTopDocked: false),
            ],
          ),
        ),
      ),
      if (_isDraggingOver) _buildDropZoneOverlay(colors),
    ],
  ),
),
),
);
}

  Widget _buildToolbarOrSpeechBar({required bool isTopDocked}) {
    final editorState = ref.watch(editorProviderFamily(_editorParams));
    final speechSession = ref.watch(speechSessionProvider);
    final audioSession = ref.watch(audioRecordingSessionProvider);
    final globalEditingStyle = ref.watch(editorEditingStyleProvider);
    final effectiveEditingStyle = editorState.effectiveEditingStyle(globalEditingStyle);
    final isWysiwyg = effectiveEditingStyle == EditorEditingStyle.wysiwyg;
    final isSuperEditor = effectiveEditingStyle == EditorEditingStyle.superEditor;

    if (editorState.isPreviewMode ||
        editorState.isReadOnly) {
      return const SizedBox.shrink();
    }

    if (!audioSession.isIdle) {
      return AudioRecordingBar(
        session: audioSession,
        onPause: _handlePauseAudioRecording,
        onResume: _handleResumeAudioRecording,
        onFinish: _handleFinishAudioRecording,
        onCancel: _handleCancelAudioRecording,
        onErrorDismiss: _handleDismissAudioError,
      );
    }

    if (!speechSession.isIdle) {
      return SpeechRecordingBar(
        session: speechSession,
        onStop: _handleStopDictation,
        onCancel: _handleCancelDictation,
        onErrorDismiss: _handleDismissSpeechError,
      );
    }

    return FormattingToolbar(
      // Visual formatting and history read the AST. Its transient segment
      // controllers can be disposed during structural history restoration.
      controller: isWysiwyg ? _contentController : (_activeTargetController ?? _contentController),
      focusNode: _activeTargetFocusNode ?? _contentFocusNode,
      richController: isWysiwyg ? _richDocumentController : null,
      superController: isSuperEditor ? _superEditorController : null,
      canUndo: isSuperEditor ? _superEditorController.canUndo : _undoRedoManager.canUndo,
      canRedo: isSuperEditor ? _superEditorController.canRedo : _undoRedoManager.canRedo,
      canDictate: editorState.isUnlocked && !editorState.isReadOnly,
      isDictating: !speechSession.isIdle,
      isTopDocked: isTopDocked,
      onUndo: isSuperEditor ? _superEditorController.undo : _undo,
      onRedo: isSuperEditor ? _superEditorController.redo : _redo,
      onNoteLinkPressed: _handleNoteLinkPrompt,
      onDictatePressed: _handleStartDictation,
      onRecordAudioPressed: _handleStartAudioRecording,
      onApplyAtomicEdit: (val) {
        if ((_activeTargetController ?? _contentController) != _contentController) {
          _undoRedoManager.pushAtomicEdit(_contentController.value);
        } else {
          _undoRedoManager.pushAtomicEdit(val);
        }
      },
      onTagPressed: _triggerTagInsertion,
      onTablePressed: _handleInsertTable,
      onImagePressed: _handleInsertImage,
      onScanPressed: _handleScanDocument,
      onPdfPressed: _handleAttachPdf,
      onFilePressed: _handleAttachFile,
    );
  }

  void _onPreviewMarkdownChanged(String newMarkdown) {
    if (_contentController.text != newMarkdown) {
      _contentController.text = newMarkdown;
      _undoRedoManager.pushAtomicEdit(_contentController.value);
      _onContentChanged();
    }
  }

  void _updateDocumentMarkdownTitle(String documentId, String newTitle) {
    final text = _contentController.text;
    final regex = RegExp(
      r'\[([^\]\n]*)\]\(qp:\/\/document\/' + RegExp.escape(documentId) + r'(\?[^\)]*)?\)',
    );
    if (regex.hasMatch(text)) {
      final newText = text.replaceAllMapped(regex, (match) {
        final queryPart = match.group(2) ?? '';
        return '[$newTitle](qp://document/$documentId$queryPart)';
      });
      _contentController.text = newText;
      _undoRedoManager.pushAtomicEdit(_contentController.value);
      _onContentChanged();
    }
  }

  void _updateAttachmentMarkdownTitle(String attachmentId, String newTitle) {
    final text = _contentController.text;
    final regex = RegExp(
      r'\[([^\]\n]*)\]\(qp:\/\/asset\/' + RegExp.escape(attachmentId) + r'(\?[^\)]*)?\)',
    );
    if (regex.hasMatch(text)) {
      final newText = text.replaceAllMapped(regex, (match) {
        final queryPart = match.group(2) ?? '';
        return '[$newTitle](qp://asset/$attachmentId$queryPart)';
      });
      _contentController.text = newText;
      _undoRedoManager.pushAtomicEdit(_contentController.value);
      _onContentChanged();
    }
  }

  void _removeAttachmentMarkdownRef(String attachmentId) {
    final text = _contentController.text;
    final regex = RegExp(
      r'!?\[([^\]\n]*)\]\(qp:\/\/asset\/' + RegExp.escape(attachmentId) + r'(\?[^\)]*)?\)\n?',
    );
    if (regex.hasMatch(text)) {
      final newText = text.replaceAll(regex, '');
      _contentController.text = newText;
      _undoRedoManager.pushAtomicEdit(_contentController.value);
      _onContentChanged();
    }
  }

  void _replaceAttachmentMarkdownRef(String oldAssetId, String newAssetId) {
    final text = _contentController.text;
    final regex = RegExp(
      r'(!?\[[^\]\n]*\]\(qp:\/\/asset\/)' + RegExp.escape(oldAssetId) + r'([^\)]*\))',
    );
    if (regex.hasMatch(text)) {
      final newText = text.replaceAllMapped(regex, (match) {
        return '${match.group(1)}$newAssetId${match.group(2)}';
      });
      _contentController.text = newText;
      _undoRedoManager.pushAtomicEdit(_contentController.value);
      _onContentChanged();
    } else if (oldAssetId.startsWith('http://') || oldAssetId.startsWith('https://')) {
      final urlRegex = RegExp(r'!\[([^\]\n]*)\]\(' + RegExp.escape(oldAssetId) + r'([^\)]*\))');
      if (urlRegex.hasMatch(text)) {
        final newText = text.replaceAllMapped(urlRegex, (match) {
          final alt = match.group(1) ?? 'Image';
          return '![$alt](qp://asset/$newAssetId)';
        });
        _contentController.text = newText;
        _undoRedoManager.pushAtomicEdit(_contentController.value);
        _onContentChanged();
      }
    }
  }

  Future<void> _handleAttachFile() async {
    final editorState = ref.read(editorProviderFamily(_editorParams));
    if (editorState.isReadOnly) return;

    try {
      final result = await FilePicker.platform.pickFiles(
        allowMultiple: true,
        withData: true,
      );

      if (result == null || result.files.isEmpty) return;

      final attachmentService = ref.read(attachmentServiceProvider);
      final validSnippets = <String>[];
      int successCount = 0;
      int failCount = 0;
      final failedNames = <String>[];

      for (final pickedFile in result.files) {
        try {
          final fileName = pickedFile.name;
          Uint8List? bytes = pickedFile.bytes;
          if (bytes == null && pickedFile.path != null) {
            bytes = await File(pickedFile.path!).readAsBytes();
          }
          if (bytes == null) {
            failCount++;
            failedNames.add(fileName);
            continue;
          }

          final res = await attachmentService.importGenericFileFromBytes(
            bytes,
            fileName: fileName,
            noteId: widget.note.id,
          );
          validSnippets.add(res.markdownSnippet);
          successCount++;
        } catch (e) {
          failCount++;
          failedNames.add(pickedFile.name);
        }
      }

      if (validSnippets.isNotEmpty) {
        // Route through the mode-aware insert path so each file renders as an
        // embedded attachment card in Super Editor and Visual modes (not a raw
        // hyperlink). Double newlines keep every snippet a standalone block.
        final combinedSnippet = '\n\n${validSnippets.join('\n\n')}\n\n';
        _insertSnippetAtCursor(combinedSnippet);
      }

      if (mounted && failCount > 0) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              successCount > 0
                  ? 'Added $successCount ${successCount == 1 ? "file" : "files"}. $failCount could not be attached.'
                  : 'Couldn\'t attach ${failedNames.join(", ")}.',
            ),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to attach file: $e'),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
    }
  }

  TextEditingController? _capturedDictationController;
  TextSelection? _capturedDictationSelection;

  Future<void> _handleStartDictation() async {
    final editorState = ref.read(editorProviderFamily(_editorParams));
    if (editorState.isReadOnly || !editorState.isUnlocked) {
      return;
    }

    final speechManager = ref.read(speechModelManagerProvider);
    final status = await speechManager.checkStatus();
    if (!status.isInstalled) {
      if (!mounted) return;
      final installed = await SpeechDownloadDialog.show(context);
      if (installed != true) return;
    }

    if (!mounted) return;

    final ctrl = _activeTargetController ?? _contentController;
    final fn = _activeTargetFocusNode ?? _contentFocusNode;
    _capturedDictationController = ctrl;
    _capturedDictationSelection = ctrl.selection.isValid
        ? ctrl.selection
        : TextSelection.collapsed(offset: ctrl.text.length);

    // Keep software keyboard visible and focus active while dictating
    if (!fn.hasFocus) {
      fn.requestFocus();
    }

    final speechService = ref.read(speechRecognitionServiceProvider);
    await speechService.startListening(
      onMaxDurationReached: _handleStopDictation,
    );
  }

  Future<void> _handleStopDictation() async {
    final speechService = ref.read(speechRecognitionServiceProvider);
    final transcript = await speechService.stopListeningAndTranscribe();

    if (!mounted) return;

    final fn = _activeTargetFocusNode ?? _contentFocusNode;
    if (!fn.hasFocus) {
      fn.requestFocus();
    }

    if (transcript != null && transcript.isNotEmpty) {
      final ctrl = _capturedDictationController ??
          _activeTargetController ??
          _contentController;
      final sel = _capturedDictationSelection ?? ctrl.selection;

      final updated = SpeechTextInsertionHelper.insertTranscript(
        currentText: ctrl.text,
        selection: sel,
        transcript: transcript,
      );

      ctrl.value = updated;
      if (ctrl != _contentController) {
        _undoRedoManager.pushAtomicEdit(_contentController.value);
      } else {
        _undoRedoManager.pushAtomicEdit(updated);
      }
      _onContentChanged();
    } else if (transcript != null && transcript.isEmpty) {
      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('No speech detected.'),
          behavior: SnackBarBehavior.floating,
          duration: Duration(seconds: 2),
          persist: false,
        ),
      );
    }
  }

  Future<void> _handleCancelDictation() async {
    final speechService = ref.read(speechRecognitionServiceProvider);
    await speechService.cancelListening();
    if (mounted) {
      final fn = _activeTargetFocusNode ?? _contentFocusNode;
      if (!fn.hasFocus) {
        fn.requestFocus();
      }
    }
  }

  void _handleDismissSpeechError() {
    final speechService = ref.read(speechRecognitionServiceProvider);
    speechService.clearError();
  }

  Future<void> _handleStartAudioRecording() async {
    final editorState = ref.read(editorProviderFamily(_editorParams));
    if (editorState.isReadOnly || !editorState.isUnlocked) {
      return;
    }

    final speechSession = ref.read(speechSessionProvider);
    if (!speechSession.isIdle) {
      await _handleCancelDictation();
    }

    // Capture cursor / logical anchor before keyboard is dismissed
    final capturedNodeId = _isSuperEditor
        ? _superEditorController.selectedNodeId
        : null;

    final capturedOffset = (_activeTargetController ?? _contentController).selection.baseOffset;

    // Dismiss software keyboard so recording panel is visible and undisturbed
    _contentFocusNode.unfocus();
    _activeTargetFocusNode?.unfocus();

    try {
      final audioService = ref.read(audioJournalRecordingServiceProvider);
      await audioService.startRecording(
        noteId: widget.note.id,
        capturedNodeId: capturedNodeId,
        capturedCaretOffset: capturedOffset,
        onMaxDurationReached: _handleFinishAudioRecording,
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Could not start recording: $e'),
            behavior: SnackBarBehavior.floating,
            persist: false,
          ),
        );
      }
    }
  }

  Future<void> _handlePauseAudioRecording() async {
    final audioService = ref.read(audioJournalRecordingServiceProvider);
    await audioService.pauseRecording();
  }

  Future<void> _handleResumeAudioRecording() async {
    final audioService = ref.read(audioJournalRecordingServiceProvider);
    await audioService.resumeRecording();
  }

  Future<void> _handleFinishAudioRecording() async {
    final audioService = ref.read(audioJournalRecordingServiceProvider);
    final session = audioService.session;
    final capturedNodeId = session.capturedNodeId;
    final startTime = session.recordingStartTime ?? DateTime.now();
    final recordedWaveform = audioService.getRecordedWaveform(count: 32);

    final file = await audioService.stopRecording();
    if (file == null || !await file.exists()) {
      return;
    }

    try {
      final attachmentService = ref.read(attachmentServiceProvider);
      final defaultTitle = AudioDurationHelper.generateDefaultTitle(startTime);

      final result = await attachmentService.importAudioRecording(
        file: file,
        userTitle: defaultTitle,
        noteId: widget.note.id,
      );

      // Cache the recorded real waveform locally so the audio remains encrypted on disk
      // while displaying the true audio waveform on the note card immediately.
      if (recordedWaveform.isNotEmpty) {
        try {
          await ref.read(audioWaveformCacheServiceProvider).cacheWaveform(
            result.attachment.id,
            recordedWaveform,
          );
        } catch (e) {
          debugPrint('[AudioJournal] Failed to cache waveform: $e');
        }
      }

      // Clean up temporary recording file
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}

      if (!mounted) return;

      if (_isSuperEditor) {
        _superEditorController.insertAttachment(
          uri: QuietPaperUri.asset(result.attachment.id).toUriString(),
          displayText: defaultTitle,
          targetNodeId: capturedNodeId,
        );
      } else {
        _insertSnippetAtCursor('\n\n${result.markdownSnippet}\n\n');
      }

      audioService.reset();
      _onContentChanged();
    } catch (e) {
      debugPrint('[AudioJournal] Ingestion error: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to save audio recording: $e'),
            behavior: SnackBarBehavior.floating,
            persist: false,
          ),
        );
      }
      audioService.reset();
    }
  }

  Future<void> _handleCancelAudioRecording() async {
    final audioService = ref.read(audioJournalRecordingServiceProvider);
    await audioService.cancelRecording();
    audioService.reset();
  }

  void _handleDismissAudioError() {
    final audioService = ref.read(audioJournalRecordingServiceProvider);
    audioService.reset();
  }

  Future<void> _handleInsertTable() async {
    final editorState = ref.read(editorProviderFamily(_editorParams));
    if (editorState.isReadOnly) return;

    final result = await TableInsertDialog.show(context);
    if (result != null) {
      if (_isSuperEditor) {
        final tableSnippet = MarkdownTableFormatter.insertTable(
          value: const TextEditingValue(),
          rows: result.rows,
          columns: result.columns,
        ).text;
        _superEditorController.insertSnippet('\n$tableSnippet\n');
        return;
      }
      if (_isWysiwyg && _richDocumentController != null) {
        _richDocumentController!.insertTable(rows: result.rows, cols: result.columns);
        return;
      }
      final updated = MarkdownTableFormatter.insertTable(
        value: _contentController.value,
        rows: result.rows,
        columns: result.columns,
      );
      _contentController.value = updated;
      _undoRedoManager.pushAtomicEdit(updated);
      _onContentChanged();

      if (!_contentFocusNode.hasFocus) {
        _contentFocusNode.requestFocus();
      }
    }
  }

  Future<void> _handleAttachPdf() async {
    final editorState = ref.read(editorProviderFamily(_editorParams));
    if (editorState.isReadOnly) return;

    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['pdf'],
        withData: true,
      );

      if (result != null && result.files.isNotEmpty) {
        final pickedFile = result.files.first;
        File? file;
        final bytes = pickedFile.bytes;
        if (pickedFile.path != null) {
          file = File(pickedFile.path!);
        } else if (bytes != null) {
          final tempDir = await getTemporaryDirectory();
          final tempFile = File(p.join(tempDir.path, pickedFile.name));
          await tempFile.writeAsBytes(bytes);
          file = tempFile;
        }

        if (file != null) {
          final docService = ref.read(documentServiceProvider);
          final res = await docService.importPdfFile(
            file: file,
            noteId: widget.note.id,
            title: pickedFile.name.replaceAll(RegExp(r'\.pdf$', caseSensitive: false), ''),
          );

          // Route through the mode-aware insert path so the PDF renders as an
          // embedded document card in Super Editor and Visual modes.
          _insertSnippetAtCursor('\n\n${res.markdownSnippet}\n\n');
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to attach PDF: $e'),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }
  }

  Future<void> _handleScanDocument() async {
    final editorState = ref.read(editorProviderFamily(_editorParams));
    if (editorState.isReadOnly) return;

    try {
      final scanResult = await DocumentScannerScreen.open(
        context,
        noteId: widget.note.id,
        initialTitle: 'Scanned Document',
      );

      if (scanResult != null) {
        // Route through the mode-aware insert path so the scan renders as an
        // embedded document card in Super Editor and Visual modes.
        _insertSnippetAtCursor('\n\n${scanResult.markdownSnippet}\n\n');
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to scan document: $e'),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }
  }

  static String _inferMimeTypeFromFileName(String fileName) {
    final ext = p.extension(fileName).toLowerCase();
    switch (ext) {
      case '.jpg':
      case '.jpeg':
        return 'image/jpeg';
      case '.png':
        return 'image/png';
      case '.webp':
        return 'image/webp';
      case '.gif':
        return 'image/gif';
      case '.svg':
        return 'image/svg+xml';
      default:
        return 'image/jpeg';
    }
  }

  Future<({Uint8List bytes, String fileName, String mimeType})?> _prepareImageForImport({
    required Uint8List rawBytes,
    required String fileName,
    String? mimeType,
  }) async {
    final resolvedMimeType = mimeType ?? _inferMimeTypeFromFileName(fileName);
    final settings = ref.read(defaultSettingsProvider);
    final compressionService = ref.read(imageCompressionServiceProvider);

    // If image is <= 500 KB, no prompt or compression is needed
    if (!compressionService.isEligibleForCompression(rawBytes.length)) {
      return (bytes: rawBytes, fileName: fileName, mimeType: resolvedMimeType);
    }

    final action = settings.imageCompressionAction;
    final preset = settings.imageCompressionPreset;

    switch (action) {
      case ImageCompressionAction.alwaysCompress:
        final compressed = await compressionService.compressImage(
          rawBytes: rawBytes,
          fileName: fileName,
          preset: preset,
          force: true,
        );
        return (
          bytes: compressed.bytes,
          fileName: compressed.fileName,
          mimeType: compressed.mimeType,
        );

      case ImageCompressionAction.keepOriginal:
        return (bytes: rawBytes, fileName: fileName, mimeType: resolvedMimeType);

      case ImageCompressionAction.ask:
        if (!mounted) return null;
        final dims = await compressionService.probeDimensions(rawBytes);
        if (!mounted) return null;

        final decision = await ImageCompressionDialog.show(
          context,
          fileName: fileName,
          byteSize: rawBytes.length,
          width: dims.width,
          height: dims.height,
          preset: preset,
        );

        if (decision == null) {
          // User cancelled
          return null;
        }

        // If user checked "Remember my choice", persist it to DefaultSettingsNotifier
        if (decision.rememberChoice) {
          final newAction = decision.choice == ImageCompressionDialogChoice.compress
              ? ImageCompressionAction.alwaysCompress
              : ImageCompressionAction.keepOriginal;
          await ref
              .read(defaultSettingsProvider.notifier)
              .setImageCompressionAction(newAction);
        }

        if (decision.choice == ImageCompressionDialogChoice.compress) {
          final compressed = await compressionService.compressImage(
            rawBytes: rawBytes,
            fileName: fileName,
            preset: preset,
            force: true,
          );
          return (
            bytes: compressed.bytes,
            fileName: compressed.fileName,
            mimeType: compressed.mimeType,
          );
        } else {
          return (bytes: rawBytes, fileName: fileName, mimeType: resolvedMimeType);
        }
    }
  }

  Future<void> _handleInsertImage() async {
    final editorState = ref.read(editorProviderFamily(_editorParams));
    if (editorState.isReadOnly) return;

    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.image,
        allowMultiple: false,
      );

      if (result != null && result.files.isNotEmpty) {
        final pickedFile = result.files.first;
        Uint8List? rawBytes;

        if (pickedFile.bytes != null) {
          rawBytes = pickedFile.bytes;
        } else if (pickedFile.path != null) {
          final file = File(pickedFile.path!);
          if (await file.exists()) {
            rawBytes = await file.readAsBytes();
          }
        }

        if (rawBytes == null || rawBytes.isEmpty) return;

        final prepared = await _prepareImageForImport(
          rawBytes: rawBytes,
          fileName: pickedFile.name,
        );
        if (prepared == null) return;

        final attachmentService = ref.read(attachmentServiceProvider);

        final importResult = await _withImportOverlay(
          title: 'Adding image',
          message: 'Encrypting & saving…',
          task: () => attachmentService.importImageFromBytes(
            prepared.bytes,
            mimeType: prepared.mimeType,
            fileName: prepared.fileName,
            noteId: widget.note.id,
            preferredAltText: prepared.fileName,
            deferOcr: true,
          ),
        );

        attachmentService.processImageOcrInBackground(
          attachmentId: importResult.attachment.id,
          imageBytes: prepared.bytes,
        );

        final snippet = '\n\n${importResult.markdownSnippet}\n\n';
        if (_isSuperEditor) {
          _insertSnippetAtCursor(snippet);
        } else {
          final val = _contentController.value;
          final text = val.text;
          final sel = val.selection;
          final start = sel.isValid ? sel.start : text.length;
          final end = sel.isValid ? sel.end : text.length;

          final newText = text.replaceRange(start, end, snippet);
          final newCursor = start + snippet.length;

          _contentController.value = TextEditingValue(
            text: newText,
            selection: TextSelection.collapsed(offset: newCursor),
          );

          if (!_contentFocusNode.hasFocus) {
            _contentFocusNode.requestFocus();
          }

          _onContentChanged();
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to insert image: $e'),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }
  }

  /// Runs a potentially slow attachment import (encryption + persistence)
  /// while showing a blocking, non-dismissible progress overlay so the UI
  /// never appears frozen. The overlay is always torn down, even on error.
  Future<T> _withImportOverlay<T>({
    required String title,
    required String message,
    required Future<T> Function() task,
  }) async {
    if (!mounted) return task();

    final overlayState = Overlay.of(context, rootOverlay: true);
    final entry = OverlayEntry(
      builder: (_) => _AttachmentProgressOverlay(
        title: title,
        message: message,
      ),
    );
    overlayState.insert(entry);

    // Let the overlay paint one frame before kicking off heavy work so the
    // spinner is visible immediately.
    await Future<void>.delayed(Duration.zero);

    try {
      return await task();
    } finally {
      entry.remove();
    }
  }

  Widget _buildDropZoneOverlay(AppColors colors) {
    return Positioned.fill(
      child: IgnorePointer(
        child: Container(
          color: colors.background.withValues(alpha: 0.88),
          padding: const EdgeInsets.all(24.0),
          child: Container(
            decoration: BoxDecoration(
              color: colors.surface.withValues(alpha: 0.7),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: colors.accent,
                width: 2.5,
              ),
            ),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 72,
                    height: 72,
                    decoration: BoxDecoration(
                      color: colors.accent.withValues(alpha: 0.12),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.file_upload_outlined,
                      size: 40,
                      color: colors.accent,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    'Drop files to attach to note',
                    style: AppTypography.title.copyWith(
                      color: colors.textPrimary,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    'Images, PDFs, and documents will be encrypted and embedded',
                    style: AppTypography.bodySmall.copyWith(
                      color: colors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _handlePaste() async {
    final editorState = ref.read(editorProviderFamily(_editorParams));
    if (editorState.isReadOnly || !editorState.isUnlocked) return;

    List<String> files = [];
    try {
      files = await const LinuxClipboardHelper().getClipboardFiles();
    } catch (_) {}

    Uint8List? imageBytes;
    if (files.isEmpty) {
      try {
        imageBytes = await const LinuxClipboardHelper().getClipboardImage();
      } catch (_) {}
    }

    String? plainText;
    if (files.isEmpty && imageBytes == null) {
      final clip = await Clipboard.getData(Clipboard.kTextPlain);
      plainText = clip?.text;
      if (plainText != null && plainText.trim().isNotEmpty) {
        final lines = const LineSplitter().convert(plainText);
        final potentialPaths = <String>[];
        for (final line in lines) {
          final trimmed = line.trim();
          if (trimmed.isEmpty) continue;
          if (trimmed.startsWith('file://')) {
            try {
              potentialPaths.add(Uri.parse(trimmed).toFilePath());
            } catch (_) {}
          } else if (trimmed.startsWith('/') && File(trimmed).existsSync()) {
            potentialPaths.add(trimmed);
          }
        }
        if (potentialPaths.isNotEmpty &&
            potentialPaths.every((p) => File(p).existsSync())) {
          files = potentialPaths;
        }
      }
    }

    // 1. Process files from clipboard
    if (files.isNotEmpty) {
      for (final path in files) {
        final file = File(path);
        if (!await file.exists()) continue;

        final ext = p.extension(path).toLowerCase();
        final name = p.basename(path);
        final nameWithoutExt = p.basenameWithoutExtension(path);

        if (['.png', '.jpg', '.jpeg', '.webp', '.gif', '.bmp', '.svg'].contains(ext)) {
          try {
            final rawBytes = await file.readAsBytes();
            final prepared = await _prepareImageForImport(
              rawBytes: rawBytes,
              fileName: name,
            );
            if (prepared == null) continue;

            final attachmentService = ref.read(attachmentServiceProvider);
            final res = await _withImportOverlay(
              title: 'Pasting image',
              message: 'Encrypting & saving…',
              task: () => attachmentService.importImageFromBytes(
                prepared.bytes,
                mimeType: prepared.mimeType,
                fileName: prepared.fileName,
                noteId: widget.note.id,
                preferredAltText: name,
                deferOcr: true,
              ),
            );
            attachmentService.processImageOcrInBackground(
              attachmentId: res.attachment.id,
              imageBytes: prepared.bytes,
            );
            _insertSnippetAtCursor('\n\n${res.markdownSnippet}\n\n');
          } catch (e) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('Failed to paste image: $e')),
              );
            }
          }
        } else if (ext == '.pdf') {
          try {
            final docService = ref.read(documentServiceProvider);
            final res = await _withImportOverlay(
              title: 'Pasting PDF',
              message: 'Encrypting & saving…',
              task: () => docService.importPdfFile(
                file: file,
                noteId: widget.note.id,
                title: nameWithoutExt,
              ),
            );
            _insertSnippetAtCursor('\n\n${res.markdownSnippet}\n\n');
          } catch (e) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('Failed to paste PDF: $e')),
              );
            }
          }
        } else {
          try {
            final bytes = await file.readAsBytes();
            final attachmentService = ref.read(attachmentServiceProvider);
            final res = await _withImportOverlay(
              title: 'Pasting file',
              message: 'Encrypting & saving…',
              task: () => attachmentService.importGenericFileFromBytes(
                bytes,
                fileName: name,
                noteId: widget.note.id,
              ),
            );
            _insertSnippetAtCursor('\n\n${res.markdownSnippet}\n\n');
          } catch (e) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text('Failed to paste file: $e')),
              );
            }
          }
        }
      }
      return;
    }

    // 2. Process raw image bytes from clipboard
    if (imageBytes != null && imageBytes.isNotEmpty) {
      try {
        final timestamp = DateTime.now().millisecondsSinceEpoch;
        final defaultName = 'pasted_image_$timestamp.png';
        final prepared = await _prepareImageForImport(
          rawBytes: imageBytes,
          fileName: defaultName,
          mimeType: 'image/png',
        );
        if (prepared == null) return;

        final attachmentService = ref.read(attachmentServiceProvider);
        final res = await _withImportOverlay(
          title: 'Pasting image',
          message: 'Encrypting & saving…',
          task: () => attachmentService.importImageFromBytes(
            prepared.bytes,
            mimeType: prepared.mimeType,
            fileName: prepared.fileName,
            noteId: widget.note.id,
            preferredAltText: 'Pasted Image',
            deferOcr: true,
          ),
        );
        attachmentService.processImageOcrInBackground(
          attachmentId: res.attachment.id,
          imageBytes: prepared.bytes,
        );
        _insertSnippetAtCursor('\n\n${res.markdownSnippet}\n\n');
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text('Failed to paste image: $e')),
          );
        }
      }
      return;
    }

    // 3. Fallback: regular text paste
    if (plainText != null && plainText.isNotEmpty) {
      // Feature 1 — Smart web links (gated, collapsed caret only). Non-empty
      // selections fall through to _insertSnippetAtCursor, which wraps the
      // selection as a titled link (Feature 4).
      if (await _maybeInsertSmartWebLink(plainText)) return;
      _insertSnippetAtCursor(plainText);
    }
  }

  /// Feature 1 — Auto-filled titles on paste. When the smart-web-links toggle is
  /// on and the pasted payload is a single web URL dropped at a collapsed caret,
  /// insert a link (display = URL) immediately, then asynchronously fetch the
  /// page title and patch the display text in place. Returns true when it took
  /// over the paste. Never blocks on the network; never logs the URL.
  Future<bool> _maybeInsertSmartWebLink(String rawText) async {
    if (!ref.read(smartWebLinksProvider)) return false;
    if (!isSingleWebUrl(rawText)) return false;
    final url = normalizeWebUrl(rawText);
    if (url == null) return false;

    final editorState = ref.read(editorProviderFamily(_editorParams));
    if (editorState.isPreviewMode) {
      ref.read(editorProviderFamily(_editorParams).notifier).togglePreviewMode();
    }

    if (_isSuperEditor) {
      if (_superEditorController.hasExpandedSelection) return false;
      _superEditorController.applyLink(url: url);
      _fetchAndPatchLinkTitle(url);
      return true;
    }
    if (_isWysiwyg && _richDocumentController != null) {
      if (!_richDocumentController!.selection.isCollapsed) return false;
      _richDocumentController!.applyLink(url: url);
      _fetchAndPatchLinkTitle(url);
      return true;
    }
    if (!_isSuperEditor && !_isWysiwyg) {
      final targetController = _activeTargetController ?? _contentController;
      if (targetController.selection.isCollapsed) {
        final offset = targetController.selection.baseOffset;
        final linkText = '[$url]($url)';
        final oldText = targetController.text;
        final newText = oldText.replaceRange(offset, offset, linkText);
        targetController.value = TextEditingValue(
          text: newText,
          selection: TextSelection.collapsed(offset: offset + linkText.length),
        );
        _fetchAndPatchLinkTitle(url);
        return true;
      }
    }
    return false;
  }

  /// Fires an async title fetch for [url] and, on success, patches the display
  /// text of the just-inserted link on whichever surface is active. The patch
  /// matches by href + unchanged display text, so a user edit cancels it.
  void _fetchAndPatchLinkTitle(String url) {
    final isSuper = _isSuperEditor;
    final isWys = _isWysiwyg;
    final richController = _richDocumentController;
    final contentCtrl = _activeTargetController ?? _contentController;
    Future.microtask(() async {
      final title = await LinkTitleFetcher().fetchTitle(url);
      if (title == null || title.isEmpty) return;
      if (!mounted) return;
      if (isSuper) {
        _superEditorController.replaceLinkDisplayText(url, title);
      } else if (isWys) {
        richController?.replaceLinkDisplayText(url, title);
      } else {
        final curText = contentCtrl.text;
        final targetPattern = '[$url]($url)';
        if (curText.contains(targetPattern)) {
          final updated = curText.replaceFirst(targetPattern, '[$title]($url)');
          contentCtrl.value = TextEditingValue(
            text: updated,
            selection: contentCtrl.selection,
          );
          ref.read(editorProviderFamily(_editorParams).notifier).updateContent(updated);
        }
      }
    });
  }

  Future<void> _handleDroppedFiles(DropDoneDetails details) async {
    if(await EmailDesktopRouter.route(context,EmailDesktopRouter.paths(details))) return;
    final editorState = ref.read(editorProviderFamily(_editorParams));
    if (editorState.isReadOnly || !editorState.isUnlocked) return;

    final resolvedPaths = <String>{};

    for (final item in details.files) {
      if (item.path.isNotEmpty) {
        resolvedPaths.add(item.path);
      }
    }

    final rawText = details.rawText;
    if (rawText != null && rawText.trim().isNotEmpty) {
      final lines = const LineSplitter().convert(rawText);
      for (final line in lines) {
        final trimmed = line.trim();
        if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
        if (trimmed.startsWith('file://')) {
          try {
            final uri = Uri.parse(trimmed);
            resolvedPaths.add(uri.toFilePath());
          } catch (_) {}
        } else if (trimmed.startsWith('/')) {
          resolvedPaths.add(trimmed);
        }
      }
    }

    if (resolvedPaths.isEmpty) return;

    for (final path in resolvedPaths) {
      final file = File(path);
      if (!await file.exists()) continue;

      final ext = p.extension(path).toLowerCase();
      final name = p.basename(path);
      final nameWithoutExt = p.basenameWithoutExtension(path);

      if (['.png', '.jpg', '.jpeg', '.webp', '.gif', '.bmp', '.svg'].contains(ext)) {
        try {
          final rawBytes = await file.readAsBytes();
          final prepared = await _prepareImageForImport(
            rawBytes: rawBytes,
            fileName: name,
          );
          if (prepared == null) continue;

          final attachmentService = ref.read(attachmentServiceProvider);
          final importResult = await _withImportOverlay(
            title: 'Adding image',
            message: 'Encrypting & saving…',
            task: () => attachmentService.importImageFromBytes(
              prepared.bytes,
              mimeType: prepared.mimeType,
              fileName: prepared.fileName,
              noteId: widget.note.id,
              preferredAltText: name,
              deferOcr: true,
            ),
          );
          attachmentService.processImageOcrInBackground(
            attachmentId: importResult.attachment.id,
            imageBytes: prepared.bytes,
          );
          _insertSnippetAtCursor('\n\n${importResult.markdownSnippet}\n\n');
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Failed to import image: $e')),
            );
          }
        }
      } else if (ext == '.pdf') {
        try {
          final docService = ref.read(documentServiceProvider);
          final res = await _withImportOverlay(
            title: 'Adding PDF',
            message: 'Encrypting & saving…',
            task: () => docService.importPdfFile(
              file: file,
              noteId: widget.note.id,
              title: nameWithoutExt,
            ),
          );
          _insertSnippetAtCursor('\n\n${res.markdownSnippet}\n\n');
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Failed to import PDF: $e')),
            );
          }
        }
      } else if (['.md', '.markdown', '.txt'].contains(ext)) {
        try {
          final content = await file.readAsString();
          _insertSnippetAtCursor('\n\n$content\n\n');
        } catch (_) {
          final bytes = await file.readAsBytes();
          final attachmentService = ref.read(attachmentServiceProvider);
          final res = await _withImportOverlay(
            title: 'Adding file',
            message: 'Encrypting & saving…',
            task: () => attachmentService.importGenericFileFromBytes(
              bytes,
              fileName: name,
              noteId: widget.note.id,
            ),
          );
          _insertSnippetAtCursor('\n\n${res.markdownSnippet}\n\n');
        }
      } else {
        try {
          final bytes = await file.readAsBytes();
          final attachmentService = ref.read(attachmentServiceProvider);
          final res = await _withImportOverlay(
            title: 'Adding file',
            message: 'Encrypting & saving…',
            task: () => attachmentService.importGenericFileFromBytes(
              bytes,
              fileName: name,
              noteId: widget.note.id,
            ),
          );
          _insertSnippetAtCursor('\n\n${res.markdownSnippet}\n\n');
        } catch (e) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Failed to import file: $e')),
            );
          }
        }
      }
    }
  }

  void _insertSnippetAtCursor(String snippet) {
    final editorState = ref.read(editorProviderFamily(_editorParams));
    if (editorState.isPreviewMode) {
      ref.read(editorProviderFamily(_editorParams).notifier).togglePreviewMode();
    }

    if (_isSuperEditor) {
      _superEditorController.insertSnippet(snippet);
      return;
    }

    if (_isWysiwyg && _richDocumentController != null) {
      // Feature 4: wrap a non-empty single-block selection around a pasted lone
      // web URL as a titled link (display = selected text) instead of replacing
      // it. Skips cross-block selections and selections already containing a
      // link, which fall through to the normal insert below.
      final rc = _richDocumentController!;
      if (!rc.selection.isCollapsed && isSingleWebUrl(snippet)) {
        final url = normalizeWebUrl(snippet);
        if (url != null && !rc.selection.spansMultipleBlocks && !rc.selectionHasLink) {
          // Mirror the toolbar link path: mutate the rich controller and let
          // MarkdownEditor's autosave propagate to the source controller.
          rc.applyLink(url: url);
          return;
        }
      }

      rc.insertMarkdownSnippet(snippet);
      final newJson = rc.toJsonString();
      _contentController.value = TextEditingValue(
        text: newJson,
        selection: TextSelection.collapsed(offset: newJson.length),
      );
      _undoRedoManager.pushAtomicEdit(_contentController.value);
      _onContentChanged();
      return;
    }

    snippet = TaskDocument.rekey(snippet);
    final targetCtrl = _activeTargetController ?? _contentController;
    final val = targetCtrl.value;
    final text = val.text;
    final sel = val.selection;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;

    final newText = text.replaceRange(start, end, snippet);
    final newCursor = start + snippet.length;

    final updated = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: newCursor),
    );

    targetCtrl.value = updated;
    _undoRedoManager.pushAtomicEdit(updated);

    final targetNode = _activeTargetFocusNode ?? _contentFocusNode;
    if (!targetNode.hasFocus) {
      targetNode.requestFocus();
    }

    _onContentChanged();

    if (mounted) {
      setState(() {});
    }
  }

  void _insertExtractedOcrText(String extractedText) {
    final clean = extractedText.trim();
    if (clean.isEmpty) return;

    final val = _contentController.value;
    final text = val.text;
    final sel = val.selection;
    final start = sel.isValid ? sel.start : text.length;
    final end = sel.isValid ? sel.end : text.length;

    final snippet = '\n\n$clean\n';
    final newText = text.replaceRange(start, end, snippet);
    final newCursor = start + snippet.length;

    final updated = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: newCursor),
    );

    _contentController.value = updated;
    _undoRedoManager.pushAtomicEdit(updated);

    if (!_contentFocusNode.hasFocus) {
      _contentFocusNode.requestFocus();
    }

    _onContentChanged();

    ScaffoldMessenger.of(context).clearSnackBars();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Extracted text inserted into note'),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  bool get isTabletEditor => widget.onClose != null;

  Widget _buildOverflowMenuPage({
    required BuildContext sheetCtx,
    required _OverflowMenuPage currentPage,
    required Note note,
    required EditorNotifier notifier,
    required bool isPreview,
    required bool isReadOnly,
    required void Function(_OverflowMenuPage page) onNavigate,
  }) {
    final colors = context.appColors;

    switch (currentPage) {
      case _OverflowMenuPage.insert:
        return Column(
          key: const ValueKey('overflow_insert_submenu'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.xs,
                0,
                AppSpacing.md,
                AppSpacing.xs,
              ),
              child: Row(
                children: [
                  IconButton(
                    icon: Icon(
                      PhosphorIconsRegular.arrowLeft,
                      color: colors.textSecondary,
                      size: 20,
                    ),
                    tooltip: 'Back',
                    onPressed: () => onNavigate(_OverflowMenuPage.main),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Text(
                    'Insert',
                    style: AppTypography.headline.copyWith(
                      color: colors.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: colors.divider),
            const SizedBox(height: AppSpacing.xs),
            ListTile(
              leading: Icon(
                PhosphorIconsRegular.image,
                color: colors.textSecondary,
              ),
              title: Text(
                'Insert image',
                style: AppTypography.bodyMedium.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                _handleInsertImage();
              },
            ),
            ListTile(
              leading: Icon(
                PhosphorIconsRegular.scan,
                color: colors.textSecondary,
              ),
              title: Text(
                'Scan document',
                style: AppTypography.bodyMedium.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                _handleScanDocument();
              },
            ),
            ListTile(
              leading: Icon(
                PhosphorIconsRegular.table,
                color: colors.textSecondary,
              ),
              title: Text(
                'Insert table',
                style: AppTypography.bodyMedium.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                _handleInsertTable();
              },
            ),
            ListTile(
              leading: Icon(
                PhosphorIconsRegular.paperclip,
                color: colors.textSecondary,
              ),
              title: Text(
                'Attach file',
                style: AppTypography.bodyMedium.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                _handleAttachFile();
              },
            ),
            ListTile(
              leading: Icon(
                PhosphorIconsRegular.waveform,
                color: colors.textSecondary,
              ),
              title: Text(
                'Record voice memo',
                style: AppTypography.bodyMedium.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                _handleStartAudioRecording();
              },
            ),
          ],
        );

      case _OverflowMenuPage.share:
        return Column(
          key: const ValueKey('overflow_share_submenu'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.xs,
                0,
                AppSpacing.md,
                AppSpacing.xs,
              ),
              child: Row(
                children: [
                  IconButton(
                    icon: Icon(
                      PhosphorIconsRegular.arrowLeft,
                      color: colors.textSecondary,
                      size: 20,
                    ),
                    tooltip: 'Back',
                    onPressed: () => onNavigate(_OverflowMenuPage.main),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Text(
                    'Share',
                    style: AppTypography.headline.copyWith(
                      color: colors.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: colors.divider),
            const SizedBox(height: AppSpacing.xs),
            ListTile(
              leading: Icon(
                Icons.ios_share_rounded,
                color: colors.textSecondary,
              ),
              title: Text(
                'Export note',
                style: AppTypography.bodyMedium.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              onTap: () async {
                Navigator.of(sheetCtx).pop();
                await ref.read(editorProviderFamily(_editorParams).notifier).saveNow();
                final currentNoteSnapshot = note.copyWith(
                  title: _titleController.text,
                  content: _contentController.text,
                );
                if (!mounted) return;
                ExportNoteSheet.show(context, note: currentNoteSnapshot);
              },
            ),
            ListTile(
              leading: Icon(
                Icons.image_outlined,
                color: colors.textSecondary,
              ),
              title: Text(
                'Share as screenshot',
                style: AppTypography.bodyMedium.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              onTap: () async {
                Navigator.of(sheetCtx).pop();
                await ref.read(editorProviderFamily(_editorParams).notifier).saveNow();
                final currentNoteSnapshot = note.copyWith(
                  title: _titleController.text,
                  content: _contentController.text,
                );
                if (!mounted) return;
                _shareAsScreenshot(currentNoteSnapshot);
              },
            ),
            ListTile(
              leading: Icon(
                Icons.link_rounded,
                color: colors.textSecondary,
              ),
              title: Text(
                'Share as URL',
                style: AppTypography.bodyMedium.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              onTap: () async {
                Navigator.of(sheetCtx).pop();
                final currentNoteSnapshot = note.copyWith(
                  title: _titleController.text,
                  content: _contentController.text,
                );
                if (currentNoteSnapshot.isShared) {
                  ShareNoteSheet.show(context, note: currentNoteSnapshot);
                  return;
                }
                final atts = await ref.read(databaseProvider).getAttachmentsForNote(note.id);
                if (!mounted) return;
                final hasAudio = atts.any((a) => !a.isDeleted && AttachmentTypeResolver.isAudio(a.mimeType, a.fileName));
                final accepted = await ShareWarningDialog.show(context, hasAudio: hasAudio);
                if (!accepted || !mounted) return;
                ShareNoteSheet.show(context, note: currentNoteSnapshot);
              },
            ),
            ListTile(
              leading: Icon(
                Icons.copy_rounded,
                color: colors.textSecondary,
              ),
              title: Text(
                'Copy markdown',
                style: AppTypography.bodyMedium.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                Clipboard.setData(
                  ClipboardData(
                    text: '${note.title}\n\n${note.content}'.trim(),
                  ),
                );
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Note copied to clipboard'),
                    duration: Duration(seconds: 2),
                  ),
                );
              },
            ),
          ],
        );

      case _OverflowMenuPage.privacy:
        final currentEditorState = ref.read(editorProviderFamily(_editorParams));
        final isNoteReadOnly = currentEditorState.isReadOnly;
        return Column(
          key: const ValueKey('overflow_privacy_submenu'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.xs,
                0,
                AppSpacing.md,
                AppSpacing.xs,
              ),
              child: Row(
                children: [
                  IconButton(
                    icon: Icon(
                      PhosphorIconsRegular.arrowLeft,
                      color: colors.textSecondary,
                      size: 20,
                    ),
                    tooltip: 'Back',
                    onPressed: () => onNavigate(_OverflowMenuPage.main),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Text(
                    'Privacy',
                    style: AppTypography.headline.copyWith(
                      color: colors.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: colors.divider),
            const SizedBox(height: AppSpacing.xs),
            ListTile(
              leading: Icon(
                isNoteReadOnly
                    ? Icons.lock_open_rounded
                    : Icons.lock_outline_rounded,
                color: colors.textSecondary,
              ),
              title: Text(
                isNoteReadOnly
                    ? 'Unlock note (Edit mode)'
                    : 'Lock note (Read-only)',
                style: AppTypography.bodyMedium.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                notifier.toggleReadOnly();
                ScaffoldMessenger.of(context).clearSnackBars();
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      !isNoteReadOnly
                          ? 'Note locked in read-only mode'
                          : 'Note unlocked for editing',
                    ),
                    duration: const Duration(seconds: 2),
                  ),
                );
              },
            ),
            if (currentEditorState.activePassword == null &&
                !note.isPasswordProtected) ...[
              ListTile(
                leading: Icon(
                  Icons.enhanced_encryption_outlined,
                  color: colors.textSecondary,
                ),
                title: Text(
                  'Protect with password',
                  style: AppTypography.bodyMedium.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
                onTap: () async {
                  Navigator.of(sheetCtx).pop();
                  final res = await SetNotePasswordDialog.show(context);
                  if (res != null) {
                    await _runNoteProtectionChange(
                      () => notifier.setPasswordProtection(
                        password: res.password,
                        hint: res.hint,
                      ),
                      successMessage: 'Note password protection enabled',
                    );
                  }
                },
              ),
            ] else ...[
              ListTile(
                leading: Icon(
                  Icons.password_rounded,
                  color: colors.textSecondary,
                ),
                title: Text(
                  'Change note password',
                  style: AppTypography.bodyMedium.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
                onTap: () async {
                  Navigator.of(sheetCtx).pop();
                  final res = await SetNotePasswordDialog.show(
                    context,
                    isChangingPassword: true,
                  );
                  if (res != null) {
                    await _runNoteProtectionChange(
                      () => notifier.setPasswordProtection(
                        password: res.password,
                        hint: res.hint,
                      ),
                      successMessage: 'Note password updated',
                    );
                  }
                },
              ),
              ListTile(
                leading: Icon(
                  Icons.no_encryption_outlined,
                  color: colors.textSecondary,
                ),
                title: Text(
                  'Remove password protection',
                  style: AppTypography.bodyMedium.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
                onTap: () async {
                  Navigator.of(sheetCtx).pop();
                  await _runNoteProtectionChange(
                    notifier.removePasswordProtection,
                    successMessage: 'Note password protection removed',
                  );
                },
              ),
              ListTile(
                leading: Icon(
                  Icons.lock_clock_outlined,
                  color: colors.textSecondary,
                ),
                title: Text(
                  'Lock note now',
                  style: AppTypography.bodyMedium.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
                onTap: () async {
                  Navigator.of(sheetCtx).pop();
                  await _runNoteProtectionChange(notifier.lockNow);
                },
              ),
            ],
          ],
        );

      case _OverflowMenuPage.editorStyle:
        final globalStyle = ref.watch(editorEditingStyleProvider);
        final currentStyle = ref.watch(editorProviderFamily(_editorParams)).effectiveEditingStyle(globalStyle);

        return Column(
          key: const ValueKey('overflow_editor_style_submenu'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.xs,
                0,
                AppSpacing.md,
                AppSpacing.xs,
              ),
              child: Row(
                children: [
                  IconButton(
                    icon: Icon(
                      PhosphorIconsRegular.arrowLeft,
                      color: colors.textSecondary,
                      size: 20,
                    ),
                    tooltip: 'Back',
                    onPressed: () => onNavigate(_OverflowMenuPage.main),
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Text(
                    'Editor Style',
                    style: AppTypography.headline.copyWith(
                      color: colors.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
            Divider(height: 1, color: colors.divider),
            const SizedBox(height: AppSpacing.xs),
            ListTile(
              leading: Icon(
                Icons.auto_awesome_rounded,
                color: colors.textSecondary,
              ),
              title: Text(
                'Super Editor',
                style: AppTypography.bodyMedium.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              subtitle: Text(
                'Block-based editor with native task checkboxes',
                style: AppTypography.caption.copyWith(
                  color: colors.textTertiary,
                ),
              ),
              trailing: currentStyle == EditorEditingStyle.superEditor
                  ? Icon(Icons.check_rounded, color: colors.accent, size: 20)
                  : null,
              onTap: () {
                _switchEditingStyle(EditorEditingStyle.superEditor, notifier, sheetCtx);
              },
            ),
            ListTile(
              leading: Icon(
                Icons.visibility_outlined,
                color: colors.textSecondary,
              ),
              title: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Visual',
                    style: AppTypography.bodyMedium.copyWith(
                      color: colors.textPrimary,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 5.5,
                      vertical: 1.5,
                    ),
                    decoration: BoxDecoration(
                      color: colors.accent.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(4.0),
                      border: Border.all(
                        color: colors.accent.withValues(alpha: 0.35),
                        width: 0.8,
                      ),
                    ),
                    child: Text(
                      'BETA',
                      style: AppTypography.caption.copyWith(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.6,
                        color: colors.accent,
                      ),
                    ),
                  ),
                ],
              ),
              subtitle: Text(
                'Clean visual writing surface without Markdown syntax',
                style: AppTypography.caption.copyWith(
                  color: colors.textTertiary,
                ),
              ),
              trailing: currentStyle == EditorEditingStyle.wysiwyg
                  ? Icon(Icons.check_rounded, color: colors.accent, size: 20)
                  : null,
              onTap: () {
                _switchEditingStyle(EditorEditingStyle.wysiwyg, notifier, sheetCtx);
              },
            ),
            ListTile(
              leading: Icon(
                Icons.code_rounded,
                color: colors.textSecondary,
              ),
              title: Text(
                'Markdown',
                style: AppTypography.bodyMedium.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              subtitle: Text(
                'Show Markdown syntax while editing',
                style: AppTypography.caption.copyWith(
                  color: colors.textTertiary,
                ),
              ),
              trailing: currentStyle == EditorEditingStyle.markdown
                  ? Icon(Icons.check_rounded, color: colors.accent, size: 20)
                  : null,
              onTap: () {
                _switchEditingStyle(EditorEditingStyle.markdown, notifier, sheetCtx);
              },
            ),
          ],
        );

      case _OverflowMenuPage.main:
        return Column(
          key: const ValueKey('overflow_main_menu'),
          mainAxisSize: MainAxisSize.min,
          children: [
            EditorQuickActionsBar(
              note: note,
              onTogglePin: () {
                Navigator.of(sheetCtx).pop();
                notifier.togglePinned();
              },
              onToggleArchive: () async {
                Navigator.of(sheetCtx).pop();
                if (note.isArchived) {
                  await notifier.unarchiveNote();
                  if (mounted) {
                    if (isTabletEditor) {
                      widget.onClose?.call();
                    } else if (Navigator.of(context).canPop()) {
                      Navigator.of(context).pop();
                    }
                    ScaffoldMessenger.of(context).clearSnackBars();
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Note unarchived'),
                        duration: Duration(seconds: 2),
                      ),
                    );
                  }
                } else {
                  await notifier.archiveNote();
                  if (mounted) {
                    if (isTabletEditor) {
                      widget.onClose?.call();
                    } else if (Navigator.of(context).canPop()) {
                      Navigator.of(context).pop();
                    }
                    ScaffoldMessenger.of(context).clearSnackBars();
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Note archived'),
                        duration: Duration(seconds: 2),
                      ),
                    );
                  }
                }
              },
              onTrash: () async {
                Navigator.of(sheetCtx).pop();
                await notifier.trashNote();
                if (mounted) {
                  if (isTabletEditor) {
                    widget.onClose?.call();
                  } else if (Navigator.of(context).canPop()) {
                    Navigator.of(context).pop();
                  }
                  ScaffoldMessenger.of(context).clearSnackBars();
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Note moved to Trash'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                }
              },
              onRestore: () async {
                Navigator.of(sheetCtx).pop();
                await notifier.restoreNote();
                if (mounted) {
                  if (isTabletEditor) {
                    widget.onClose?.call();
                  } else if (Navigator.of(context).canPop()) {
                    Navigator.of(context).pop();
                  }
                  ScaffoldMessenger.of(context).clearSnackBars();
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(
                      content: Text('Note restored'),
                      duration: Duration(seconds: 2),
                    ),
                  );
                }
              },
              onDeletePermanently: () async {
                Navigator.of(sheetCtx).pop();
                final confirmed = await showDialog<bool>(
                  context: context,
                  builder: (dCtx) => AlertDialog(
                    backgroundColor: colors.surface,
                    shape: const RoundedRectangleBorder(
                      borderRadius: BorderRadius.all(AppRadii.rLg),
                    ),
                    title: Text(
                      'Delete permanently?',
                      style: AppTypography.headline.copyWith(
                        color: colors.textPrimary,
                        fontSize: 19,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    content: Text(
                      'This note will be permanently deleted.\nThis action cannot be undone.',
                      style: AppTypography.bodySmall.copyWith(
                        color: colors.textSecondary,
                        height: 1.4,
                      ),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.of(dCtx).pop(false),
                        child: Text(
                          'Cancel',
                          style: AppTypography.bodyMedium.copyWith(
                            color: colors.textSecondary,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: () => Navigator.of(dCtx).pop(true),
                        child: Text(
                          'Delete Permanently',
                          style: AppTypography.bodyMedium.copyWith(
                            color: colors.error,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                    ],
                  ),
                );
                if (confirmed == true) {
                  await notifier.deletePermanently();
                  if (mounted) {
                    if (isTabletEditor) {
                      widget.onClose?.call();
                    } else if (Navigator.of(context).canPop()) {
                      Navigator.of(context).pop();
                    }
                    ScaffoldMessenger.of(context).clearSnackBars();
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Note permanently deleted'),
                        duration: Duration(seconds: 2),
                      ),
                    );
                  }
                }
              },
            ),
            Divider(height: 16, color: colors.divider),
            if (!note.isTrashed) ...[
              if (TemplateService.eligible(note,
                  readOnly: isReadOnly,
                  locked: !ref.read(editorProviderFamily(_editorParams)).isUnlocked ||
                      ref.read(editorProviderFamily(_editorParams)).activePassword != null))
                FutureBuilder<Note?>(
                  future: ref.read(notesRepositoryProvider).getNoteById(note.id),
                  builder: (context, snapshot) => snapshot.data == null
                      ? const SizedBox.shrink()
                      : ListTile(
                          leading: Icon(Icons.description_outlined, color: colors.textSecondary),
                          title: const Text('Save as Template'),
                          onTap: () {
                            Navigator.of(sheetCtx).pop();
                            _saveAsTemplate();
                          },
                        ),
                ),
              if (!isPreview && !isReadOnly) ...[
                ListTile(
                  leading: Icon(
                    PhosphorIconsRegular.plusCircle,
                    color: colors.textSecondary,
                  ),
                  title: Text(
                    'Insert',
                    style: AppTypography.bodyMedium.copyWith(
                      color: colors.textPrimary,
                    ),
                  ),
                  trailing: Icon(
                    PhosphorIconsRegular.caretRight,
                    color: colors.textTertiary,
                    size: 18,
                  ),
                  onTap: () => onNavigate(_OverflowMenuPage.insert),
                ),
              ],
              ListTile(
                leading: Icon(
                  Icons.search_rounded,
                  color: colors.textSecondary,
                ),
                title: Text(
                  'Find in note',
                  style: AppTypography.bodyMedium.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  _openSearch();
                },
              ),
              ListTile(
                leading: Icon(
                  Icons.tag_rounded,
                  color: colors.textSecondary,
                ),
                title: Text(
                  'Add tags',
                  style: AppTypography.bodyMedium.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
                onTap: () {
                  Navigator.of(sheetCtx).pop();
                  TagEditorBar.showAddTagDialog(
                    context, notifier.addTag,
                    existingTags: ref.read(editorProviderFamily(_editorParams)).note.tags,
                    onAddTags: notifier.addTags,
                  );
                },
              ),
              ListTile(
                leading: Icon(
                  Icons.ios_share_rounded,
                  color: colors.textSecondary,
                ),
                title: Text(
                  'Share',
                  style: AppTypography.bodyMedium.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
                trailing: Icon(
                  PhosphorIconsRegular.caretRight,
                  color: colors.textTertiary,
                  size: 18,
                ),
                onTap: () => onNavigate(_OverflowMenuPage.share),
              ),
              ListTile(
                leading: Icon(
                  Icons.shield_outlined,
                  color: colors.textSecondary,
                ),
                title: Text(
                  'Privacy',
                  style: AppTypography.bodyMedium.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
                trailing: Icon(
                  PhosphorIconsRegular.caretRight,
                  color: colors.textTertiary,
                  size: 18,
                ),
                onTap: () => onNavigate(_OverflowMenuPage.privacy),
              ),
              Builder(
                builder: (bCtx) {
                  final globalStyle = ref.watch(editorEditingStyleProvider);
                  final currentStyle = ref.watch(editorProviderFamily(_editorParams)).effectiveEditingStyle(globalStyle);
                  final isCurrentWysiwyg = currentStyle == EditorEditingStyle.wysiwyg;

                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ListTile(
                        leading: Icon(
                          isCurrentWysiwyg ? Icons.code_rounded : Icons.visibility_outlined,
                          color: colors.textSecondary,
                        ),
                        title: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              isCurrentWysiwyg ? 'Edit Markdown' : 'Edit Visually',
                              style: AppTypography.bodyMedium.copyWith(
                                color: colors.textPrimary,
                              ),
                            ),
                            if (!isCurrentWysiwyg && currentStyle != EditorEditingStyle.superEditor) ...[
                              const SizedBox(width: 8),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5.5,
                                  vertical: 1.5,
                                ),
                                decoration: BoxDecoration(
                                  color: colors.accent.withValues(alpha: 0.12),
                                  borderRadius: BorderRadius.circular(4.0),
                                  border: Border.all(
                                    color: colors.accent.withValues(alpha: 0.35),
                                    width: 0.8,
                                  ),
                                ),
                                child: Text(
                                  'BETA',
                                  style: AppTypography.caption.copyWith(
                                    fontSize: 9.5,
                                    fontWeight: FontWeight.w700,
                                    letterSpacing: 0.6,
                                    color: colors.accent,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        subtitle: Text(
                          isCurrentWysiwyg
                              ? 'Show raw Markdown syntax'
                              : 'Hide Markdown syntax (Beta)',
                          style: AppTypography.caption.copyWith(
                            color: colors.textTertiary,
                          ),
                        ),
                        onTap: () {
                          _switchEditingStyle(
                            isCurrentWysiwyg ? EditorEditingStyle.markdown : EditorEditingStyle.wysiwyg,
                            notifier,
                            sheetCtx,
                          );
                        },
                      ),
                      ListTile(
                        leading: Icon(
                          currentStyle == EditorEditingStyle.superEditor
                              ? Icons.auto_awesome_rounded
                              : Icons.tune_rounded,
                          color: colors.textSecondary,
                        ),
                        title: Text(
                          'Editor style (${currentStyle.label})',
                          style: AppTypography.bodyMedium.copyWith(
                            color: colors.textPrimary,
                          ),
                        ),
                        subtitle: Text(
                          currentStyle.description,
                          style: AppTypography.caption.copyWith(
                            color: colors.textTertiary,
                          ),
                        ),
                        trailing: Icon(
                          PhosphorIconsRegular.caretRight,
                          color: colors.textTertiary,
                          size: 18,
                        ),
                        onTap: () => onNavigate(_OverflowMenuPage.editorStyle),
                      ),
                    ],
                  );
                },
              ),
            ] else ...[
              ListTile(
                leading: Icon(
                  Icons.ios_share_rounded,
                  color: colors.textSecondary,
                ),
                title: Text(
                  'Share',
                  style: AppTypography.bodyMedium.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
                trailing: Icon(
                  PhosphorIconsRegular.caretRight,
                  color: colors.textTertiary,
                  size: 18,
                ),
                onTap: () => onNavigate(_OverflowMenuPage.share),
              ),
            ],
            ListTile(
              leading: Icon(
                Icons.info_outline_rounded,
                color: colors.textSecondary,
              ),
              title: Text(
                'Note details',
                style: AppTypography.bodyMedium.copyWith(
                  color: colors.textPrimary,
                ),
              ),
              onTap: () {
                Navigator.of(sheetCtx).pop();
                final currentNote = ref
                    .read(editorProviderFamily(_editorParams))
                    .note
                    .copyWith(
                      content: _contentController.text,
                      title: _titleController.text,
                    );
                showDialog(
                  context: context,
                  builder: (_) => EditorStatsDialog(
                    note: currentNote,
                    onOpenVersionHistory: () {
                      VersionHistorySheet.show(
                        context,
                        note: note,
                        currentTitle: _titleController.text,
                        currentContent: _contentController.text,
                        currentTags: note.tags,
                        onRestoreVersion: _restoreVersion,
                      );
                    },
                  ),
                );
              },
            ),
          ],
        );
    }
  }

  Future<void> _saveAsTemplate() async {
    // The menu checks source persistence; the service revalidates the newest
    // persisted note after flushing, including deletion while the dialog opens.
    final service = ref.read(templateServiceProvider);
    await showTemplateNameDialog(
      context: context,
      initialName: _titleController.text.trim().isEmpty
          ? 'Untitled Template' : _titleController.text,
      onSave: (name) async {
        final current = ref.read(editorProviderFamily(_editorParams));
        await service.saveNoteAsTemplate(
          noteId: current.note.id,
          name: name,
          readOnly: current.isReadOnly,
          locked: !current.isUnlocked || current.activePassword != null,
          flush: () async {
            _bodyEditorKey.currentState?.flushPendingChanges();
            await ref
                .read(editorProviderFamily(_editorParams).notifier)
                .flushForTemplate();
          },
        );
      },
    );
  }

  void _switchEditingStyle(
    EditorEditingStyle newStyle,
    EditorNotifier notifier,
    BuildContext sheetCtx,
  ) {
    Navigator.of(sheetCtx).pop();
    final globalStyle = ref.read(editorEditingStyleProvider);
    final currentStyle = ref.read(editorProviderFamily(_editorParams)).effectiveEditingStyle(globalStyle);
    if (currentStyle == newStyle) return;

    // Segment controllers belong to the outgoing surface. Detach every toolbar
    // listener before source conversion can replace or dispose those fields.
    _activeTargetFocusNode?.unfocus();
    _setActiveTarget(_contentController, _contentFocusNode);


    if (currentStyle == EditorEditingStyle.wysiwyg && newStyle != EditorEditingStyle.wysiwyg) {
      if (_richDocumentController != null) {
        final md = _richDocumentController!.toMarkdown();
        _contentController.text = md;
        notifier.updateContent(md);
      }
    } else if (currentStyle != EditorEditingStyle.wysiwyg && newStyle == EditorEditingStyle.wysiwyg) {
      if (_richDocumentController != null) {
        _richDocumentController!.setMarkdown(_contentController.text);
        final json = _richDocumentController!.toJsonString();
        _contentController.text = json;
        notifier.updateContent(json);
      }
    }

    notifier.setPerNoteEditingStyle(newStyle);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _contentFocusNode.requestFocus();
    });
  }

  void _showOverflowMenu(
    BuildContext context,
    Note note,
    EditorNotifier notifier,
  ) {
    final colors = context.appColors;
    final isPreview = ref.read(editorProviderFamily(_editorParams)).isPreviewMode;
    final isReadOnly = ref.read(editorProviderFamily(_editorParams)).isReadOnly;
    _OverflowMenuPage currentPage = _OverflowMenuPage.main;

    QuietAdaptiveModal.show(
      context: context,
      type: AdaptiveModalType.popover,
      anchorKey: _overflowButtonKey,
      maxWidth: 340,
      backgroundColor: colors.surface,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (sheetContext, setSheetState) {
            return SafeArea(
              child: AnimatedSize(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeInOutCubic,
                child: SingleChildScrollView(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 180),
                      child: _buildOverflowMenuPage(
                        sheetCtx: ctx,
                        currentPage: currentPage,
                        note: note,
                        notifier: notifier,
                        isPreview: isPreview,
                        isReadOnly: isReadOnly,
                        onNavigate: (page) {
                          setSheetState(() {
                            currentPage = page;
                          });
                        },
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _shareAsScreenshot(Note noteSnapshot) async {
    String? suppliedPassword;
    if (noteSnapshot.isPasswordProtected) {
      final passResult = await PromptPasswordDialog.show(
        context,
        title: 'Unlock Note to Share',
        hint: 'Enter note password',
        actionLabel: 'Share',
      );
      if (!mounted) return;
      if (passResult == null || passResult.isEmpty) return;
      suppliedPassword = passResult;
    }

    if (!mounted) return;

    try {
      final exportService = ref.read(exportServiceProvider);
      final highlighter = ref.read(syntaxHighlighterProvider);
      final resolver = ref.read(syntaxLanguageResolverProvider);
      final typography = ref.read(typographySettingsProvider);

      ScaffoldMessenger.of(context).clearSnackBars();
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Preparing note screenshot...'),
          duration: Duration(seconds: 2),
        ),
      );

      final request = ExportRequest(
        noteId: noteSnapshot.id,
        format: ExportFormat.image,
        includeMetadata: true,
        includeAttachments: true,
        attachmentStrategy: AttachmentExportStrategy.embedLocally,
        imageOptions: const ImageExportOptions(),
        shareAfterExport: true,
        notePassword: suppliedPassword,
      );

      await exportService.exportNote(
        request,
        imageRasterizer: ({required snapshot, required request}) {
          if (!mounted) throw StateError('EditorScreen unmounted');
          return NoteImageRasterizer.rasterizeNote(
            context: context,
            snapshot: snapshot,
            request: request,
            highlighter: highlighter,
            resolver: resolver,
            typography: typography,
          );
        },
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).clearSnackBars();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Failed to share screenshot: $e'),
            duration: const Duration(seconds: 4),
          ),
        );
      }
    }
  }

  Widget _buildAttachedResourcesBar(BuildContext context, AppColors colors) {
    final db = ref.watch(databaseProvider);
    return StreamBuilder<List<DocumentEntity>>(
      stream: db.watchDocumentsForNote(widget.note.id),
      builder: (context, snapshot) {
        final docs = snapshot.data ?? const [];
        if (docs.isEmpty) return const SizedBox.shrink();

        return Padding(
          padding: const EdgeInsets.only(bottom: 12.0),
          child: Wrap(
            spacing: 8.0,
            runSpacing: 6.0,
            children: docs.map((doc) {
              final lowerTitle = doc.title.toLowerCase();
              final isWebSnapshot = doc.source == DocumentSource.webSnapshot.identifier ||
                  doc.source == 'web_snapshot' ||
                  doc.mimeType == 'text/html' ||
                  lowerTitle.contains('(web snapshot)') ||
                  lowerTitle.endsWith('.html') ||
                  lowerTitle.endsWith('.htm');
              return Material(
                color: colors.surface,
                borderRadius: BorderRadius.circular(16),
                child: InkWell(
                  borderRadius: BorderRadius.circular(16),
                  onTap: () {
                    if (isWebSnapshot) {
                      WebSnapshotViewerScreen.open(
                        context,
                        documentId: doc.id,
                        title: doc.title,
                      );
                    } else {
                      DocumentViewerScreen.open(
                        context,
                        documentId: doc.id,
                        title: doc.title,
                      );
                    }
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: colors.divider, width: 0.8),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          isWebSnapshot ? Icons.language_rounded : Icons.picture_as_pdf_rounded,
                          size: 14,
                          color: colors.accent,
                        ),
                        const SizedBox(width: 6),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 220),
                          child: Text(
                            isWebSnapshot ? 'Web Snapshot' : (doc.title.isNotEmpty ? doc.title : 'Document'),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: colors.textPrimary,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Icon(
                          Icons.arrow_forward_rounded,
                          size: 12,
                          color: colors.textTertiary,
                        ),
                      ],
                    ),
                  ),
                ),
              );
            }).toList(),
          ),
        );
      },
    );
  }
}

class _AudioSummaryFooter extends ConsumerStatefulWidget {
  const _AudioSummaryFooter({required this.noteId, required this.colors});

  final String noteId;
  final AppColors colors;

  @override
  ConsumerState<_AudioSummaryFooter> createState() => _AudioSummaryFooterState();
}

class _AudioSummaryFooterState extends ConsumerState<_AudioSummaryFooter> {
  List<AttachmentEntity> _audioAttachments = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(_AudioSummaryFooter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.noteId != widget.noteId) {
      _load();
    }
  }

  Future<void> _load() async {
    try {
      final db = ref.read(databaseProvider);
      final atts = await db.getAttachmentsForNote(widget.noteId);
      if (!mounted) return;
      final audioList = atts
          .where((a) =>
              !a.isDeleted &&
              AttachmentTypeResolver.isAudio(a.mimeType, a.fileName))
          .toList();
      setState(() {
        _audioAttachments = audioList;
      });
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    if (_audioAttachments.isEmpty) return const SizedBox.shrink();

    final count = _audioAttachments.length;
    int totalSeconds = 0;
    for (final att in _audioAttachments) {
      final isWav = att.mimeType.contains('wav') || att.fileName.endsWith('.wav');
      final bytesPerSec = isWav ? 32000 : 16000;
      if (att.byteSize > 0) {
        totalSeconds += (att.byteSize / bytesPerSec).round();
      }
    }

    final durStr = AudioDurationHelper.formatDurationHuman(Duration(seconds: totalSeconds));
    final countStr = '$count ${count == 1 ? "recording" : "recordings"}';
    final summaryText = '$countStr · $durStr total';
    final typography = ref.watch(typographySettingsProvider);
    final bodyFont = FontFamilyHelper.resolveBodyFontFamily(typography.bodyFontFamily);

    return Padding(
      padding: const EdgeInsets.only(top: 18.0, bottom: 8.0),
      child: Text(
        summaryText,
        style: FontFamilyHelper.getTextStyle(
          fontFamily: bodyFont,
          baseStyle: TextStyle(
            color: widget.colors.textTertiary,
            fontSize: typography.scaleFontSize(12.5),
            fontWeight: FontWeight.w500,
            letterSpacing: typography.letterSpacing,
          ),
        ),
      ),
    );
  }
}

/// Blocking, non-dismissible progress overlay shown while an attachment is
/// encrypted and persisted. Absorbs pointer events so the editor cannot be
/// mutated mid-import.
class _AttachmentProgressOverlay extends StatelessWidget {
  const _AttachmentProgressOverlay({
    required this.title,
    required this.message,
  });

  final String title;
  final String message;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    return Positioned.fill(
      child: Material(
        type: MaterialType.transparency,
        child: Stack(
          children: [
            const ModalBarrier(dismissible: false, color: Color(0x59000000)),
            Center(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.xl,
                  vertical: AppSpacing.lg,
                ),
                constraints: const BoxConstraints(minWidth: 220, maxWidth: 320),
                decoration: BoxDecoration(
                  color: colors.elevated,
                  borderRadius: BorderRadius.circular(AppRadii.lg),
                  border: Border.all(color: colors.borderSubtle),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.18),
                      blurRadius: 24,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(
                        strokeWidth: 2.4,
                        valueColor: AlwaysStoppedAnimation<Color>(colors.accent),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.md),
                    Flexible(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            title,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: colors.textPrimary,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            message,
                            style: TextStyle(
                              fontSize: 12,
                              color: colors.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
