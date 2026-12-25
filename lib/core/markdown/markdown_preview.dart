import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:markdown/markdown.dart' as md;
import '../audio/application/audio_transcript_markdown_helper.dart';
import '../audio/domain/audio_transcript_models.dart';
import '../../app/theme/app_colors.dart';
import '../../app/theme/app_radii.dart';
import '../../app/theme/app_spacing.dart';
import '../../app/theme/app_typography.dart';
import '../../features/editor/application/rich_document_serializer.dart';
import '../../features/editor/application/link_preview_metadata.dart';
import '../../features/editor/domain/rich_document.dart';
import '../../features/editor/domain/task_metadata.dart';
import '../../features/tasks/presentation/task_row_parts.dart';
import '../../features/editor/presentation/widgets/link_enhance_button.dart';
import '../../features/editor/presentation/widgets/link_preview_card.dart';
import '../web_clipper/link_title_fetcher.dart';
import '../utils/font_family_helper.dart';
import '../utils/link_launcher_helper.dart';
import '../journal/application/activity_storage_service.dart';
import '../journal/domain/journal_moment.dart';
import '../journal/domain/journal_mood.dart';
import '../../features/editor/presentation/widgets/tag_editor_bar.dart';
import '../../features/import/application/markdown_frontmatter_parser.dart';
import '../../features/settings/application/typography_provider.dart';
import '../location/location_service.dart';
import '../attachments/presentation/quiet_asset_image_view.dart';
import '../attachments/presentation/viewer_image_item.dart';
import '../documents/document_models.dart';
import '../documents/document_provider.dart';
import '../documents/presentation/document_viewer_screen.dart';
import '../documents/presentation/quiet_document_card.dart';
import '../../features/web_clipper/presentation/web_snapshot_viewer_screen.dart';
import '../uri/quiet_paper_uri.dart';
import '../widgets/intelligent_heading_scrollbar.dart';
import 'markdown_chunker.dart';
import 'markdown_highlight.dart';
import 'quiet_code_block_element_builder.dart';
import '../syntax/application/syntax_provider.dart';
import '../../features/editor/presentation/editor_screen.dart';
import '../../features/editor/presentation/widgets/backlinks_section.dart';
import '../../features/notes/application/notes_provider.dart';
import '../../features/notes/domain/note_model.dart';
import '../../features/settings/application/default_settings_provider.dart';
import '../../features/settings/application/settings_provider.dart';
import 'markdown_checklist_helper.dart';
import 'quiet_math_markdown_extension.dart';


class QuietMarkdownPreview extends ConsumerStatefulWidget {
  const QuietMarkdownPreview({
    super.key,
    required this.markdownData,
    this.noteId,
    this.title,
    this.tags,
    this.onAddTag,
    this.onRemoveTag,
    this.header,
    this.scrollController,
    this.physics = const AlwaysScrollableScrollPhysics(),
    this.padding,
    this.selectable = true,
    this.shrinkWrap = false,
    this.onTapLink,
    this.searchQuery,
    this.onDocumentRenamed,
    this.onAttachmentRenamed,
    this.onAttachmentDeleted,
    this.onAttachmentReplaced,
    this.onInsertText,
    this.onOpenLinkedNote,
    this.softLineBreak = true,
    this.showScrollbar = true,
    this.onMarkdownChanged,
    this.interactiveChecklists,
    this.titleFetcher,
  });

  final String markdownData;
  final String? noteId;
  final String? title;
  final List<String>? tags;

  final ValueChanged<String>? onAddTag;
  final ValueChanged<String>? onRemoveTag;
  final Widget? header;
  final ScrollController? scrollController;
  final ScrollPhysics physics;
  final EdgeInsetsGeometry? padding;
  final bool selectable;
  final bool shrinkWrap;
  final MarkdownTapLinkCallback? onTapLink;
  final String? searchQuery;
  final void Function(String documentId, String newTitle)? onDocumentRenamed;
  final void Function(String attachmentId, String newTitle)? onAttachmentRenamed;
  final void Function(String attachmentId)? onAttachmentDeleted;
  final void Function(String oldAssetId, String newAssetId)? onAttachmentReplaced;
  final void Function(String text)? onInsertText;
  final void Function(Note note, {bool initialPreviewMode})? onOpenLinkedNote;
  final bool softLineBreak;
  final bool showScrollbar;
  final ValueChanged<String>? onMarkdownChanged;
  final bool? interactiveChecklists;
  final LinkTitleFetcher? titleFetcher;


  @override
  ConsumerState<QuietMarkdownPreview> createState() => _QuietMarkdownPreviewState();
}

class _QuietMarkdownPreviewState extends ConsumerState<QuietMarkdownPreview> {
  static final RegExp _imageSyntaxRegex = RegExp(
    r'''!\[([^\]]*?)\]\((?:<([^>]+)>|([^\s\)]+))(?:\s+["']([^"']*)["'])?\)''',
  );
  static final RegExp _captionLineRegex = RegExp(
    r'^\s*(?:\*|_)([^*\n\r_]+)(?:\*|_)\s*$',
  );

  late ParsedMarkdown _parsedMarkdown;
  late List<String> _chunks;
  List<int> _chunkChecklistBaseIndices = const [];
  List<ViewerImageItem> _documentImages = [];
  Map<String, AudioTranscriptData> _audioTranscripts = const {};

  @override
  void initState() {
    super.initState();
    _processMarkdown();
  }

  @override
  void didUpdateWidget(QuietMarkdownPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.markdownData != widget.markdownData) {
      _processMarkdown();
    }
  }

  void _processMarkdown() {
    var rawText = widget.markdownData;
    if (RichDocument.isJson(rawText)) {
      try {
        final doc = RichDocument.fromJson(jsonDecode(rawText) as Map<String, dynamic>);
        rawText = const RichDocumentSerializer().serialize(doc);
      } catch (_) {}
    }
    _audioTranscripts = AudioTranscriptMarkdownHelper.extractAllTranscripts(rawText);
    _parsedMarkdown = MarkdownFrontmatterParser.parse(rawText);
    final previewBody = AudioTranscriptMarkdownHelper.stripTranscriptBlockquotesForPreview(
      _parsedMarkdown.contentBody,
    );
    _chunks = MarkdownChunker.split(previewBody);
    _documentImages = _extractDocumentImages(previewBody);

    final baseIndices = <int>[];
    int currentBase = 0;
    for (final chunk in _chunks) {
      baseIndices.add(currentBase);
      currentBase += MarkdownChecklistHelper.countChecklistItems(chunk);
    }
    _chunkChecklistBaseIndices = baseIndices;
  }

  List<ViewerImageItem> _extractDocumentImages(String content) {
    if (content.isEmpty) return const [];
    final images = <ViewerImageItem>[];
    final matches = _imageSyntaxRegex.allMatches(content).toList();

    for (final match in matches) {
      final alt = match.group(1)?.trim();
      final rawTarget = (match.group(2) ?? match.group(3))?.trim() ?? '';
      final title = match.group(4)?.trim();

      final qpUri = QuietPaperUri.tryParse(rawTarget);
      if (qpUri != null && qpUri.isDocument) {
        continue;
      }

      String? caption;
      final matchEnd = match.end;
      final contentAfter = content.substring(matchEnd);
      final afterLines = contentAfter.split('\n');
      for (var j = 0; j < afterLines.length && j < 3; j++) {
        final line = afterLines[j].trim();
        if (line.isEmpty) continue;
        final capMatch = _captionLineRegex.firstMatch(line);
        if (capMatch != null) {
          caption = capMatch.group(1)?.trim();
        }
        break;
      }

      if (qpUri != null && qpUri.isAsset) {
        images.add(
          ViewerImageItem(
            assetId: qpUri.resourceId,
            url: rawTarget,
            altText: alt,
            title: title,
            caption: caption,
          ),
        );
      } else {
        images.add(
          ViewerImageItem(
            url: rawTarget,
            altText: alt,
            title: title,
            caption: caption,
          ),
        );
      }
    }

    return images;
  }

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final typography = ref.watch(typographySettingsProvider);
    final smartWebLinks = ref.watch(smartWebLinksProvider);

    final headingFont = FontFamilyHelper.resolveHeadingFontFamily(
      typography.headingFontFamily ?? typography.bodyFontFamily,
    );
    final bodyFont = FontFamilyHelper.resolveBodyFontFamily(
      typography.bodyFontFamily,
    );
    final codeFont = typography.codeFontFamily ?? 'monospace';
    final baseFontSize = typography.fontSize;
    final baseHeight = typography.lineHeight;
    final baseLetterSpacing = typography.letterSpacing;

    final customStyleSheet = MarkdownStyleSheet(
      h1: FontFamilyHelper.getTextStyle(
        fontFamily: headingFont,
        baseStyle: TextStyle(
          fontSize: typography.scaledHeading1Size,
          fontWeight: FontWeight.w700,
          height: baseHeight,
          letterSpacing: baseLetterSpacing - 0.3,
          color: colors.textPrimary,
        ),
      ),
      h2: FontFamilyHelper.getTextStyle(
        fontFamily: headingFont,
        baseStyle: TextStyle(
          fontSize: typography.scaledHeading2Size,
          fontWeight: FontWeight.w700,
          height: baseHeight,
          letterSpacing: baseLetterSpacing - 0.2,
          color: colors.textPrimary,
        ),
      ),
      h3: FontFamilyHelper.getTextStyle(
        fontFamily: headingFont,
        baseStyle: TextStyle(
          fontSize: typography.scaledHeading3Size,
          fontWeight: FontWeight.w600,
          height: baseHeight,
          letterSpacing: baseLetterSpacing,
          color: colors.textPrimary,
        ),
      ),
      h4: FontFamilyHelper.getTextStyle(
        fontFamily: headingFont,
        baseStyle: TextStyle(
          fontSize: typography.scaledHeading4Size,
          fontWeight: FontWeight.w700,
          height: baseHeight,
          letterSpacing: baseLetterSpacing,
          color: colors.textPrimary,
        ),
      ),
      h5: FontFamilyHelper.getTextStyle(
        fontFamily: headingFont,
        baseStyle: TextStyle(
          fontSize: typography.scaledHeading5Size,
          fontWeight: FontWeight.w700,
          height: baseHeight,
          letterSpacing: baseLetterSpacing,
          color: colors.textPrimary,
        ),
      ),
      h6: FontFamilyHelper.getTextStyle(
        fontFamily: headingFont,
        baseStyle: TextStyle(
          fontSize: typography.scaledHeading6Size,
          fontWeight: FontWeight.w700,
          height: baseHeight,
          letterSpacing: baseLetterSpacing,
          color: colors.textPrimary,
        ),
      ),
      p: FontFamilyHelper.getTextStyle(
        fontFamily: bodyFont,
        baseStyle: TextStyle(
          fontSize: baseFontSize,
          fontWeight: FontWeight.w400,
          height: baseHeight,
          letterSpacing: baseLetterSpacing,
          color: colors.textPrimary,
        ),
      ),
      pPadding: const EdgeInsets.only(bottom: AppSpacing.md),
      blockquote: FontFamilyHelper.getTextStyle(
        fontFamily: bodyFont,
        baseStyle: TextStyle(
          fontSize: baseFontSize,
          fontStyle: FontStyle.italic,
          fontWeight: FontWeight.w400,
          height: baseHeight,
          letterSpacing: baseLetterSpacing,
          color: colors.textSecondary,
        ),
      ),
      blockquoteDecoration: BoxDecoration(
        color: colors.surface,
        border: Border(
          left: BorderSide(color: colors.accent, width: 3),
        ),
        borderRadius: const BorderRadius.only(
          topRight: AppRadii.rSm,
          bottomRight: AppRadii.rSm,
        ),
      ),
      blockquotePadding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.compact,
      ),
      code: FontFamilyHelper.getTextStyle(
        fontFamily: codeFont,
        baseStyle: TextStyle(
          fontSize: typography.scaledCodeSize,
          height: baseHeight,
          color: colors.accentDark,
          backgroundColor: colors.tagBackground,
        ),
      ),
      codeblockDecoration: BoxDecoration(
        color: colors.codeBackground,
        borderRadius: AppRadii.borderSm,
        border: Border.all(color: colors.codeBorder),
      ),
      codeblockPadding: EdgeInsets.zero,
      horizontalRuleDecoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: colors.divider, width: 1),
        ),
      ),
      listBullet: FontFamilyHelper.getTextStyle(
        fontFamily: bodyFont,
        baseStyle: TextStyle(
          fontSize: baseFontSize,
          height: baseHeight,
          color: colors.accent,
        ),
      ),
      listBulletPadding: const EdgeInsets.only(right: AppSpacing.sm),
      a: FontFamilyHelper.getTextStyle(
        fontFamily: bodyFont,
        baseStyle: TextStyle(
          fontSize: baseFontSize,
          height: baseHeight,
          color: colors.accent,
          decoration: TextDecoration.underline,
          decorationColor: colors.accent.withValues(alpha: 0.5),
        ),
      ),
      tableHead: FontFamilyHelper.getTextStyle(
        fontFamily: headingFont,
        baseStyle: TextStyle(
          fontSize: baseFontSize * 0.9,
          fontWeight: FontWeight.w600,
          height: baseHeight,
          letterSpacing: baseLetterSpacing,
          color: colors.textPrimary,
        ),
      ),
      tableBody: FontFamilyHelper.getTextStyle(
        fontFamily: bodyFont,
        baseStyle: TextStyle(
          fontSize: baseFontSize * 0.9,
          fontWeight: FontWeight.w400,
          height: baseHeight,
          letterSpacing: baseLetterSpacing,
          color: colors.textPrimary,
        ),
      ),
      tableBorder: TableBorder.all(color: colors.divider, width: 1),
      tableHeadAlign: TextAlign.left,
      tablePadding: const EdgeInsets.all(AppSpacing.sm),
      del: FontFamilyHelper.getTextStyle(
        fontFamily: bodyFont,
        baseStyle: TextStyle(
          fontSize: baseFontSize,
          fontWeight: FontWeight.w400,
          height: baseHeight,
          letterSpacing: baseLetterSpacing,
          color: colors.textTertiary,
          decoration: TextDecoration.lineThrough,
          decorationColor: colors.textTertiary,
        ),
      ),
    );

    final effectiveTitle = (widget.title != null && widget.title!.trim().isNotEmpty)
        ? widget.title!.trim()
        : (_parsedMarkdown.title?.trim() ?? '');

    final hasHeader = widget.header != null ||
        effectiveTitle.isNotEmpty ||
        _parsedMarkdown.hasDisplayableMetadata ||
        (widget.tags != null && widget.tags!.isNotEmpty);

    final effectiveOnTapLink = widget.onTapLink ??
        (text, href, title) async {
          final target = (href != null && href.isNotEmpty) ? href : text;
          final qpUri = QuietPaperUri.tryParse(target);
          if (qpUri != null && qpUri.isDocument) {
            try {
              final doc = await ref.read(documentServiceProvider).database.getDocument(qpUri.resourceId);
              final lowerText = text.toLowerCase();
              final lowerDocTitle = (doc?.title ?? '').toLowerCase();
              final isSnapshot = (doc != null &&
                      (doc.source == DocumentSource.webSnapshot.identifier ||
                          doc.source == 'web_snapshot' ||
                          doc.mimeType == 'text/html' ||
                          lowerDocTitle.contains('(web snapshot)') ||
                          lowerDocTitle.endsWith('.html') ||
                          lowerDocTitle.endsWith('.htm'))) ||
                  lowerText.contains('web snapshot') ||
                  lowerText.contains('(web snapshot)') ||
                  lowerText.endsWith('.html');

              if (isSnapshot) {
                if (context.mounted) {
                  await WebSnapshotViewerScreen.open(
                    context,
                    documentId: qpUri.resourceId,
                    title: text.isNotEmpty ? text : (doc?.title ?? 'Web Snapshot'),
                    sourceUrl: _parsedMarkdown.source,
                  );
                }
                return;
              }
            } catch (_) {}

            if (context.mounted) {
              final renamed = await DocumentViewerScreen.openUri(
                context,
                uri: qpUri,
                title: text.isNotEmpty ? text : 'Scanned Document',
              );
              if (renamed != null && renamed.isNotEmpty && renamed != text && widget.onDocumentRenamed != null) {
                widget.onDocumentRenamed!(qpUri.resourceId, renamed);
              }
            }
            return;
          }

          if (qpUri != null && qpUri.isNote) {
            if (context.mounted) {
              final notesRepo = ref.read(notesRepositoryProvider);
              final targetNote = await notesRepo.getNoteById(qpUri.resourceId);
              if (targetNote != null) {
                if (targetNote.isTrashed) {
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).clearSnackBars();
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text('Note "${targetNote.displayTitle}" is in Trash.'),
                        duration: const Duration(seconds: 3),
                      ),
                    );
                  }
                } else if (context.mounted) {
                  if (widget.onOpenLinkedNote != null) {
                    widget.onOpenLinkedNote!(targetNote, initialPreviewMode: true);
                  } else {
                    await Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => EditorScreen(
                          note: targetNote,
                          initialPreviewMode: true,
                        ),
                      ),
                    );
                  }
                }

              } else if (context.mounted) {
                ScaffoldMessenger.of(context).clearSnackBars();
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('This note is no longer available.'),
                    duration: Duration(seconds: 3),
                  ),
                );
              }
            }
            return;
          }
          LinkLauncherHelper.handleLinkTap(context, target);
        };



    Widget buildHeader() {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.header != null) widget.header!,
          if (effectiveTitle.isNotEmpty) ...[
            Text(
              effectiveTitle,
              textAlign: TextAlign.left,
              style: FontFamilyHelper.getTextStyle(
                fontFamily: headingFont,
                baseStyle: AppTypography.editorTitle.copyWith(
                  color: colors.textPrimary,
                  fontSize: typography.scaledTitleSize,
                  letterSpacing: baseLetterSpacing - 0.4,
                ),
              ),
            ),
            const SizedBox(height: 20.0),
          ],
          if (_parsedMarkdown.hasDisplayableMetadata) ...[
            QuietFrontmatterCard(
              metadata: _parsedMarkdown,
              onTapLink: effectiveOnTapLink,
            ),
            const SizedBox(height: AppSpacing.sm),
          ],
          if (widget.tags != null && widget.tags!.isNotEmpty) ...[
            TagEditorBar(
              tags: widget.tags!,
              onAddTag: widget.onAddTag ?? (_) {},
              onRemoveTag: widget.onRemoveTag ?? (_) {},
            ),
            const SizedBox(height: AppSpacing.xs),
          ],
        ],
      );
    }

    final effectivePadding = widget.padding ??
        const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.md,
        );

    final inlineSyntaxes = <md.InlineSyntax>[
      HighlightSyntax(),
      QuietDocumentSyntax(),
      QuietAttachmentSyntax(),
      MathBracketInlineSyntax(),
      MathDollarInlineSyntax(),
      _TaskDescriptionSyntax(),
    ];
    final blockSyntaxes = <md.BlockSyntax>[
      const LinkPreviewBlockSyntax(),
      const MathBlockSyntax(),
    ];
    final highlighter = ref.watch(syntaxHighlighterProvider);
    final resolver = ref.watch(syntaxLanguageResolverProvider);

    void handleEnhanceWebLink(String url, String newTitle) {
      if (widget.onMarkdownChanged == null) return;
      final current = widget.markdownData;
      final escapedUrl = RegExp.escape(url);
      final bracketLinkRegex = RegExp(r'\[([^\]]*)\]\((?:<' + escapedUrl + r'>|' + escapedUrl + r')\)');
      if (bracketLinkRegex.hasMatch(current)) {
        final updated = current.replaceFirst(bracketLinkRegex, '[$newTitle]($url)');
        widget.onMarkdownChanged!(updated);
        return;
      }
      final autolinkRegex = RegExp(r'<' + escapedUrl + r'>');
      if (autolinkRegex.hasMatch(current)) {
        final updated = current.replaceFirst(autolinkRegex, '[$newTitle]($url)');
        widget.onMarkdownChanged!(updated);
        return;
      }
      if (current.contains(url)) {
        final updated = current.replaceFirst(url, '[$newTitle]($url)');
        widget.onMarkdownChanged!(updated);
      }
    }

    final builders = <String, MarkdownElementBuilder>{
      'mark': HighlightElementBuilder(colors),
      'qp-task-description': _TaskDescriptionBuilder(),
      'math': QuietMathElementBuilder(),
      'mathblock': QuietMathBlockElementBuilder(),
      'quietdoc': QuietDocumentElementBuilder(
        onDocumentRenamed: widget.onDocumentRenamed,
      ),
      'quietattachment': QuietAttachmentElementBuilder(
        onAttachmentRenamed: widget.onAttachmentRenamed,
        onAttachmentDeleted: widget.onAttachmentDeleted,
        transcripts: _audioTranscripts,
      ),
      'linkpreview': LinkPreviewElementBuilder(
        smartWebLinks: smartWebLinks,
        onTapLink: effectiveOnTapLink,
        onEnhanceLink: widget.onMarkdownChanged != null ? handleEnhanceWebLink : null,
        titleFetcher: widget.titleFetcher,
      ),
      'a': WebLinkElementBuilder(
        colors: colors,
        onTapLink: effectiveOnTapLink,
        onEnhanceLink: widget.onMarkdownChanged != null ? handleEnhanceWebLink : null,
        titleFetcher: widget.titleFetcher,
      ),
      'pre': QuietCodeBlockElementBuilder(
        colors: colors,
        typography: typography,
        highlighter: highlighter,
        resolver: resolver,
        searchQuery: widget.searchQuery,
      ),
    };

    if (widget.searchQuery != null && widget.searchQuery!.trim().isNotEmpty) {
      inlineSyntaxes.add(SearchMatchSyntax(widget.searchQuery!.trim()));
      builders['searchmark'] = SearchMatchElementBuilder(colors);
    }

    Widget customImageBuilder(Uri uri, String? title, String? alt) {
      var uriString = uri.toString().trim();
      if (uriString.startsWith('<') && uriString.endsWith('>')) {
        uriString = uriString.substring(1, uriString.length - 1).trim();
      }
      String? parsedTitle = (title != null && title.trim().isNotEmpty) ? title.trim() : null;

      if (uriString.contains(' ') || uriString.contains('"') || uriString.contains("'")) {
        final spaceIdx = uriString.indexOf(' ');
        if (spaceIdx != -1) {
          final trailing = uriString.substring(spaceIdx + 1).trim();
          uriString = uriString.substring(0, spaceIdx).trim();
          if (parsedTitle == null || parsedTitle.isEmpty) {
            parsedTitle = trailing.replaceAll('"', '').replaceAll("'", '').trim();
          }
        }
      }

      final qpUri = QuietPaperUri.tryParse(uriString);
      if (qpUri != null && qpUri.isDocument) {
        return QuietDocumentCard(
          documentId: qpUri.resourceId,
          title: (alt != null && alt.isNotEmpty)
              ? alt
              : (title ?? 'Scanned Document'),
          uriString: uriString,
        );
      }

      final matchingIndex = _documentImages.indexWhere((img) =>
          (qpUri != null && qpUri.isAsset && img.assetId == qpUri.resourceId) ||
          img.url == uriString ||
          (alt != null && alt.isNotEmpty && img.altText == alt));

      final matchingItem = matchingIndex >= 0 ? _documentImages[matchingIndex] : null;

      final resolvedAlt = matchingItem?.altText ??
          ((alt != null && alt.trim().isNotEmpty) ? alt.trim() : title?.trim());
      final resolvedTitle = matchingItem?.title ??
          ((title != null && title.trim().isNotEmpty && title.trim() != resolvedAlt)
              ? title.trim()
              : (parsedTitle != resolvedAlt ? parsedTitle : null));
      final resolvedCaption = matchingItem?.caption;

      if (qpUri != null && qpUri.isAsset) {
        return QuietAssetImageView(
          assetId: qpUri.resourceId,
          altText: resolvedAlt,
          title: resolvedTitle,
          caption: resolvedCaption,
          noteId: widget.noteId,
          onInsertText: widget.onInsertText,
          onAttachmentReplaced: widget.onAttachmentReplaced,
          galleryImages: _documentImages.isNotEmpty ? _documentImages : null,
          imageIndex: matchingIndex >= 0 ? matchingIndex : null,
        );
      }

      return QuietAssetImageView(
        url: uriString,
        altText: resolvedAlt,
        title: resolvedTitle,
        caption: resolvedCaption,
        noteId: widget.noteId,
        onInsertText: widget.onInsertText,
        onAttachmentReplaced: widget.onAttachmentReplaced,
        galleryImages: _documentImages.isNotEmpty ? _documentImages : null,
        imageIndex: matchingIndex >= 0 ? matchingIndex : null,
      );
    }

    final defaultSettings = ref.watch(defaultSettingsProvider);
    final isChecklistInteractive =
        (widget.interactiveChecklists ?? defaultSettings.interactiveChecklistsInPreview) &&
            widget.onMarkdownChanged != null;

    void handleToggleCheckbox(int globalIndex) {
      final updatedMarkdown = MarkdownChecklistHelper.toggleChecklistItem(
        widget.markdownData,
        globalIndex,
      );
      if (updatedMarkdown != widget.markdownData) {
        widget.onMarkdownChanged?.call(updatedMarkdown);
      }
    }

    Widget buildCheckboxWidget({
      required bool checked,
      required int itemIndex,
    }) {
      final icon = Icon(
        taskCheckboxIcon(checked),
        size: 19.0,
        color: checked ? colors.accent : colors.textTertiary,
      );

      final box = Container(
        width: 28.0,
        height: 28.0,
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.only(right: 4.0),
        child: icon,
      );

      if (!isChecklistInteractive) {
        return box;
      }

      return MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => handleToggleCheckbox(itemIndex),
          child: box,
        ),
      );
    }

    Widget buildChunkMarkdownBody({
      required String chunk,
      required int chunkIndex,
      required Key key,
    }) {
      final baseIndex = _chunkChecklistBaseIndices.length > chunkIndex
          ? _chunkChecklistBaseIndices[chunkIndex]
          : 0;
      final previewData = MarkdownChecklistHelper.preparePreviewMarkdown(
        chunk, includeTaskDescriptions: true,
      );

      return _QuietMarkdownChunkWidget(
        key: key,
        data: previewData,
        baseIndex: baseIndex,
        customStyleSheet: customStyleSheet,
        inlineSyntaxes: inlineSyntaxes,
        blockSyntaxes: blockSyntaxes,
        builders: builders,
        customImageBuilder: customImageBuilder,
        effectiveOnTapLink: effectiveOnTapLink,
        softLineBreak: widget.softLineBreak,
        buildCheckbox: buildCheckboxWidget,
      );
    }

    Widget content;
    if (widget.shrinkWrap) {
      if (_chunks.isEmpty) {
        content = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hasHeader) buildHeader(),
            MarkdownBody(
              key: ValueKey('preview_empty_${widget.searchQuery ?? ''}'),
              data: '*No content*',
              selectable: false,
              styleSheet: customStyleSheet,
              inlineSyntaxes: inlineSyntaxes,
              blockSyntaxes: blockSyntaxes,
              builders: builders,
              checkboxBuilder: (bool checked) => buildCheckboxWidget(
                checked: checked,
                itemIndex: 0,
              ),
              // ignore: deprecated_member_use
              imageBuilder: customImageBuilder,
              extensionSet: md.ExtensionSet.gitHubFlavored,
              onTapLink: effectiveOnTapLink,
              softLineBreak: widget.softLineBreak,
            ),
          ],
        );
      } else {
        content = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hasHeader) buildHeader(),
            ..._chunks.asMap().entries.map(
              (entry) => buildChunkMarkdownBody(
                chunk: entry.value,
                chunkIndex: entry.key,
                key: ValueKey('preview_chunk_${entry.value.hashCode}_${entry.key}_${widget.searchQuery ?? ''}'),
              ),
            ),
            if (widget.noteId != null)
              BacklinksSection(
                noteId: widget.noteId!,
                onOpenNote: (note) {
                  if (widget.onOpenLinkedNote != null) {
                    widget.onOpenLinkedNote!(note, initialPreviewMode: true);
                  } else {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => EditorScreen(
                          note: note,
                          initialPreviewMode: true,
                        ),
                      ),
                    );
                  }
                },
              ),

          ],
        );
      }
    } else {
      final headerCount = hasHeader ? 1 : 0;
      final bodyCount = _chunks.isEmpty ? 1 : _chunks.length;
      final backlinksCount = widget.noteId != null ? 1 : 0;
      const footerCount = 1;
      final totalCount = headerCount + bodyCount + backlinksCount + footerCount;

      content = ListView.builder(
        controller: widget.scrollController,
        physics: widget.physics,
        padding: effectivePadding,
        itemCount: totalCount,
        itemBuilder: (context, index) {
          Widget item;
          if (hasHeader && index == 0) {
            item = buildHeader();
          } else {
            final bodyIndex = index - headerCount;
            if (bodyIndex < bodyCount) {
              if (_chunks.isEmpty) {
                item = MarkdownBody(
                  key: ValueKey('preview_empty_${widget.searchQuery ?? ''}'),
                  data: '*No content*',
                  selectable: false,
                  styleSheet: customStyleSheet,
                  inlineSyntaxes: inlineSyntaxes,
                  blockSyntaxes: blockSyntaxes,
                  builders: builders,
                  checkboxBuilder: (bool checked) => buildCheckboxWidget(
                    checked: checked,
                    itemIndex: 0,
                  ),
                  // ignore: deprecated_member_use
                  imageBuilder: customImageBuilder,
                  extensionSet: md.ExtensionSet.gitHubFlavored,
                  onTapLink: effectiveOnTapLink,
                  softLineBreak: widget.softLineBreak,
                );
              } else {
                item = buildChunkMarkdownBody(
                  chunk: _chunks[bodyIndex],
                  chunkIndex: bodyIndex,
                  key: ValueKey('preview_body_${bodyIndex}_${widget.searchQuery ?? ''}'),
                );
              }
            } else if (widget.noteId != null && bodyIndex == bodyCount) {
              item = BacklinksSection(
                noteId: widget.noteId!,
                onOpenNote: (note) {
                  if (widget.onOpenLinkedNote != null) {
                    widget.onOpenLinkedNote!(note, initialPreviewMode: true);
                  } else {
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => EditorScreen(
                          note: note,
                          initialPreviewMode: true,
                        ),
                      ),
                    );
                  }
                },
              );
            } else {
              item = const SizedBox(height: 120.0);
            }
          }

          return Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: typography.paragraphWidth.maxWidth,
              ),
              child: item,
            ),
          );
        },
      );
    }

    content = ScrollConfiguration(
      behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
      child: content,
    );


    if (widget.selectable) {
      content = SelectionArea(child: content);
    }

    if (widget.scrollController != null && widget.showScrollbar && !widget.shrinkWrap) {
      content = IntelligentHeadingScrollbar(
        scrollController: widget.scrollController!,
        markdownData: widget.markdownData,
        title: effectiveTitle,
        child: content,
      );
    }

    return content;
  }
}

/// A clean editorial card displaying frontmatter properties (author, source, created date, description)
/// with subtle icons inspired by Obsidian properties and styled with Bear Notes warmth.
class QuietFrontmatterCard extends StatelessWidget {
  const QuietFrontmatterCard({
    super.key,
    required this.metadata,
    this.onTapLink,
  });

  final ParsedMarkdown metadata;
  final MarkdownTapLinkCallback? onTapLink;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;
    final compactRows = <Widget>[];
    final wideRows = <Widget>[];

    // 1. Author (compact)
    if (metadata.author != null && metadata.author!.trim().isNotEmpty) {
      compactRows.add(
        _PropertyRow(
          icon: Icons.person_outline_rounded,
          label: 'Author',
          child: Text(
            metadata.author!.trim(),
            style: AppTypography.bodySmall.copyWith(
              color: colors.textPrimary,
            ),
          ),
        ),
      );
    }

    // 2. Created date (compact)
    if (metadata.createdAt != null ||
        (metadata.createdRaw != null && metadata.createdRaw!.trim().isNotEmpty)) {
      String displayDate;
      if (metadata.createdAt != null) {
        displayDate = DateFormat('MMM d, yyyy').format(metadata.createdAt!);
      } else {
        displayDate = metadata.createdRaw!.trim();
      }

      compactRows.add(
        _PropertyRow(
          icon: Icons.calendar_today_outlined,
          label: 'Created',
          child: Text(
            displayDate,
            style: AppTypography.bodySmall.copyWith(
              color: colors.textPrimary,
            ),
          ),
        ),
      );
    }

    // 3. Moment (compact)
    if (metadata.moment != null && metadata.moment!.trim().isNotEmpty) {
      final moment = JournalMoment.fromKey(metadata.moment);
      final label = moment?.label ?? metadata.moment!.trim();
      final icon = moment?.icon ?? Icons.auto_awesome_outlined;

      compactRows.add(
        _PropertyRow(
          icon: icon,
          label: 'Moment',
          child: Text(
            label,
            style: AppTypography.bodySmall.copyWith(
              color: colors.textPrimary,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      );
    }

    // 4. Mood (compact)
    if (metadata.mood != null) {
      final mood = JournalMood.fromLevel(metadata.mood);
      final emoji = mood?.emoji ?? '😊';
      final label = mood != null ? '${mood.label} (${mood.level}/10)' : '${metadata.mood}/10';

      compactRows.add(
        _PropertyRow(
          icon: Icons.sentiment_satisfied_alt_rounded,
          label: 'Mood',
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(emoji, style: const TextStyle(fontSize: 14)),
              const SizedBox(width: 6.0),
              Text(
                label,
                style: AppTypography.bodySmall.copyWith(
                  color: colors.textPrimary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      );
    }

    // 5. Weather (compact)
    if (metadata.weather != null && metadata.weather!.isNotEmpty) {
      final weather = metadata.weather!;
      compactRows.add(
        _PropertyRow(
          icon: weather.icon,
          label: 'Weather',
          child: Text(
            '${weather.temperatureString}, ${weather.condition}',
            style: AppTypography.bodySmall.copyWith(
              color: colors.textPrimary,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
      );
    }

    // 6. Location with Open in Maps (wide)
    if (metadata.location != null && metadata.location!.isNotEmpty) {
      final loc = metadata.location!;
      final hasAddress = loc.address.trim().isNotEmpty;
      final hasCoords = loc.coordinatesString.isNotEmpty;

      Widget openInMapsButton() => InkWell(
        borderRadius: AppRadii.borderSm,
        onTap: () {
          LocationService().openInMaps(
            loc.latitude,
            loc.longitude,
            address: loc.address,
          );
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6.0, vertical: 3.0),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.map_outlined,
                size: 13.0,
                color: colors.accent,
              ),
              const SizedBox(width: 4.0),
              Text(
                'Open in Maps',
                style: AppTypography.caption.copyWith(
                  color: colors.accent,
                  fontWeight: FontWeight.w600,
                  fontSize: 11.5,
                ),
              ),
            ],
          ),
        ),
      );

      if (hasAddress) {
        wideRows.add(
          _PropertyRow(
            icon: Icons.place_outlined,
            label: 'Location',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  loc.displayString,
                  style: AppTypography.bodySmall.copyWith(
                    color: colors.textPrimary,
                    height: 1.35,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 3.0),
                  child: Row(
                    children: [
                      if (hasCoords)
                        Expanded(
                          child: Text(
                            loc.coordinatesString,
                            style: AppTypography.caption.copyWith(
                              color: colors.textTertiary,
                              fontSize: 11,
                            ),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        )
                      else
                        const Spacer(),
                      openInMapsButton(),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      } else {
        wideRows.add(
          _PropertyRow(
            icon: Icons.place_outlined,
            label: 'Location',
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    loc.displayString,
                    style: AppTypography.bodySmall.copyWith(
                      color: colors.textPrimary,
                    ),
                  ),
                ),
                openInMapsButton(),
              ],
            ),
          ),
        );
      }
    }

    // 7. Activities (wide)
    if (metadata.activities.isNotEmpty) {
      wideRows.add(
        _PropertyRow(
          icon: Icons.directions_run_rounded,
          label: 'Activities',
          child: Wrap(
            spacing: 6.0,
            runSpacing: 4.0,
            children: metadata.activities.map((actId) {
              final activity = ActivityStorageService.findActivitySync(actId);
              final label = activity?.label ??
                  (actId.isNotEmpty
                      ? actId[0].toUpperCase() + actId.substring(1)
                      : actId);
              final icon = activity?.icon ?? Icons.label_outline_rounded;

              return Container(
                padding: const EdgeInsets.symmetric(horizontal: 7.0, vertical: 2.5),
                decoration: BoxDecoration(
                  color: colors.surfaceSubtle,
                  borderRadius: BorderRadius.circular(AppRadii.sm),
                  border: Border.all(
                    color: colors.divider.withValues(alpha: 0.6),
                    width: 0.8,
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: 12.0, color: colors.textSecondary),
                    const SizedBox(width: 4.0),
                    Text(
                      label,
                      style: AppTypography.caption.copyWith(
                        color: colors.textPrimary,
                        fontWeight: FontWeight.w500,
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ),
              );
            }).toList(),
          ),
        ),
      );
    }

    // 8. Source (compact)
    if (metadata.source != null && metadata.source!.trim().isNotEmpty) {
      final source = metadata.source!.trim();
      final isUrl = source.startsWith('http://') ||
          source.startsWith('https://') ||
          source.startsWith('www.');

      compactRows.add(
        _PropertyRow(
          icon: Icons.link_rounded,
          label: 'Source',
          child: isUrl
              ? InkWell(
                  borderRadius: AppRadii.borderSm,
                  onTap: () {
                    final targetUrl = source.startsWith('www.')
                        ? 'https://$source'
                        : source;
                    onTapLink?.call(targetUrl, targetUrl, targetUrl);
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 1.0),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Flexible(
                          child: Text(
                            source,
                            style: AppTypography.bodySmall.copyWith(
                              color: colors.accent,
                              decoration: TextDecoration.underline,
                              decorationColor: colors.accent.withValues(alpha: 0.4),
                            ),
                          ),
                        ),
                        const SizedBox(width: 4.0),
                        Icon(
                          Icons.open_in_new_rounded,
                          size: 13.0,
                          color: colors.accent,
                        ),
                      ],
                    ),
                  ),
                )
              : Text(
                  source,
                  style: AppTypography.bodySmall.copyWith(
                    color: colors.textPrimary,
                  ),
                ),
        ),
      );
    }

    // 9. Description (wide)
    if (metadata.description != null && metadata.description!.trim().isNotEmpty) {
      wideRows.add(
        _PropertyRow(
          icon: Icons.notes_rounded,
          label: 'Description',
          child: Text(
            metadata.description!.trim(),
            style: AppTypography.bodySmall.copyWith(
              color: colors.textPrimary,
              height: 1.45,
            ),
          ),
        ),
      );
    }

    if (compactRows.isEmpty && wideRows.isEmpty) {
      return const SizedBox.shrink();
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final isMultiCol = constraints.maxWidth >= 560;
        final contentChildren = <Widget>[];

        if (isMultiCol && compactRows.isNotEmpty) {
          for (int i = 0; i < compactRows.length; i += 2) {
            if (contentChildren.isNotEmpty) {
              contentChildren.add(
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4.0),
                  child: Divider(
                    color: colors.divider.withValues(alpha: 0.4),
                    height: 1,
                    thickness: 0.5,
                  ),
                ),
              );
            }
            final item1 = compactRows[i];
            final item2 = (i + 1 < compactRows.length) ? compactRows[i + 1] : null;
            contentChildren.add(
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(child: item1),
                  const SizedBox(width: AppSpacing.md),
                  Expanded(
                    child: item2 ?? const SizedBox.shrink(),
                  ),
                ],
              ),
            );
          }
          for (final wideItem in wideRows) {
            if (contentChildren.isNotEmpty) {
              contentChildren.add(
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4.0),
                  child: Divider(
                    color: colors.divider.withValues(alpha: 0.4),
                    height: 1,
                    thickness: 0.5,
                  ),
                ),
              );
            }
            contentChildren.add(wideItem);
          }
        } else {
          final allRows = [...compactRows, ...wideRows];
          for (int i = 0; i < allRows.length; i++) {
            if (i > 0) {
              contentChildren.add(
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4.0),
                  child: Divider(
                    color: colors.divider.withValues(alpha: 0.4),
                    height: 1,
                    thickness: 0.5,
                  ),
                ),
              );
            }
            contentChildren.add(allRows[i]);
          }
        }

        return Container(
          margin: const EdgeInsets.only(bottom: AppSpacing.sm),
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.md,
            vertical: AppSpacing.compact,
          ),
          decoration: BoxDecoration(
            color: colors.surface,
            borderRadius: AppRadii.borderMd,
            border: Border.all(
              color: colors.divider.withValues(alpha: 0.7),
              width: 1,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: contentChildren,
          ),
        );
      },
    );
  }
}

class _PropertyRow extends StatelessWidget {
  const _PropertyRow({
    required this.icon,
    required this.label,
    required this.child,
  });

  final IconData icon;
  final String label;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColors;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3.0),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 2.5),
            child: Icon(
              icon,
              size: 14.0,
              color: colors.textTertiary,
            ),
          ),
          const SizedBox(width: 8.0),
          SizedBox(
            width: 80.0,
            child: Padding(
              padding: const EdgeInsets.only(top: 1.0),
              child: Text(
                label,
                style: AppTypography.caption.copyWith(
                  color: colors.textSecondary,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
          const SizedBox(width: 4.0),
          Expanded(child: child),
        ],
      ),
    );
  }
}

class _TaskDescriptionSyntax extends md.InlineSyntax {
  _TaskDescriptionSyntax()
    : super('<!-- ${MarkdownChecklistHelper.previewTaskMarker}' r' [^<>\r\n]+ -->');

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final comment = match[0]!.replaceFirst(
      MarkdownChecklistHelper.previewTaskMarker, 'qp-task:v1',
    );
    final description = TaskMetadata.parseTerminal(' $comment').metadata?.description;
    if (description == null) return false;
    parser.addNode(md.Element.text('qp-task-description', description));
    return true;
  }
}

class _TaskDescriptionBuilder extends MarkdownElementBuilder {
  @override
  Widget visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) => Text.rich(
    TextSpan(text: '\n${element.textContent}', style: taskDescriptionStyle(context)),
  );
}

class _QuietMarkdownChunkWidget extends StatelessWidget {
  const _QuietMarkdownChunkWidget({
    super.key,
    required this.data,
    required this.baseIndex,
    required this.customStyleSheet,
    required this.inlineSyntaxes,
    required this.blockSyntaxes,
    required this.builders,
    required this.customImageBuilder,
    required this.effectiveOnTapLink,
    required this.softLineBreak,
    required this.buildCheckbox,
  });

  final String data;
  final int baseIndex;
  final MarkdownStyleSheet customStyleSheet;
  final List<md.InlineSyntax> inlineSyntaxes;
  final List<md.BlockSyntax> blockSyntaxes;
  final Map<String, MarkdownElementBuilder> builders;
  final Widget Function(Uri uri, String? title, String? alt) customImageBuilder;
  final MarkdownTapLinkCallback? effectiveOnTapLink;
  final bool softLineBreak;
  final Widget Function({required bool checked, required int itemIndex})
      buildCheckbox;

  @override
  Widget build(BuildContext context) {
    int localIndex = 0;

    return MarkdownBody(
      // Occupy the paragraph column even when a checklist has short labels.
      fitContent: false,
      data: data,
      selectable: false,
      styleSheet: customStyleSheet,
      inlineSyntaxes: inlineSyntaxes,
      blockSyntaxes: blockSyntaxes,
      builders: builders,
      checkboxBuilder: (bool checked) {
        final itemIndex = baseIndex + localIndex;
        localIndex++;
        return buildCheckbox(checked: checked, itemIndex: itemIndex);
      },
      // ignore: deprecated_member_use
      imageBuilder: customImageBuilder,
      extensionSet: md.ExtensionSet.gitHubFlavored,
      onTapLink: effectiveOnTapLink,
      softLineBreak: softLineBreak,
    );
  }
}

/// Block syntax that recognizes a baked web-link preview: a standalone
/// `[title](http(s)://…)` line *immediately* followed by a `qp-link-preview`
/// sentinel-comment line. It emits a single `<linkpreview>` element carrying
/// the link + raw sentinel so [LinkPreviewElementBuilder] can decode it, and
/// consumes both source lines so the sentinel never renders as text.
///
/// When the current line is a lone link that is NOT followed by a sentinel, the
/// syntax yields (returns `null` without advancing) so the standard paragraph
/// syntax renders it as an ordinary link.
class LinkPreviewBlockSyntax extends md.BlockSyntax {
  const LinkPreviewBlockSyntax();

  @override
  RegExp get pattern => RegExp(
        r'^\[([^\]]*)\]\((https?://[^)\s]+)(?:\s+"[^"]*")?\)\s*$',
      );

  @override
  bool canParse(md.BlockParser parser) {
    final line = parser.current.content;
    if (!pattern.hasMatch(line)) {
      return false;
    }
    final next = parser.next;
    return next != null && isLinkPreviewComment(next.content);
  }

  @override
  md.Node? parse(md.BlockParser parser) {
    final line = parser.current.content;
    final match = pattern.firstMatch(line);
    final next = parser.next;
    if (match == null || next == null || !isLinkPreviewComment(next.content)) {
      return null;
    }

    final title = match.group(1) ?? '';
    final url = match.group(2) ?? '';
    final comment = next.content.trim();

    // Consume the link line and the sentinel comment line.
    parser.advance();
    parser.advance();

    // Use md.Element.empty so no inlines are generated, preventing
    // flutter_markdown's `_inlines.isEmpty` assertion failure during build.
    return md.Element.empty('linkpreview')
      ..attributes['title'] = title
      ..attributes['url'] = url
      ..attributes['comment'] = comment;
  }
}

/// Builds the read-only web-link preview element produced by
/// [LinkPreviewBlockSyntax]. Renders a [LinkPreviewCard] when Smart Web Links
/// are enabled, otherwise a plain tappable link. Both route taps through the
/// preview's [onTapLink] (which funnels to [LinkLauncherHelper.handleLinkTap]).
class LinkPreviewElementBuilder extends MarkdownElementBuilder {
  LinkPreviewElementBuilder({
    required this.smartWebLinks,
    this.onTapLink,
    this.onEnhanceLink,
    this.titleFetcher,
  });

  final bool smartWebLinks;
  final MarkdownTapLinkCallback? onTapLink;
  final void Function(String url, String newTitle)? onEnhanceLink;
  final LinkTitleFetcher? titleFetcher;

  @override
  bool isBlockElement() => true;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final title = element.attributes['title'] ?? element.textContent;
    final url = element.attributes['url'] ?? '';
    final comment = element.attributes['comment'] ?? '';

    final block = decodeLinkPreview(
      linkLine: '[$title]($url)',
      commentLine: comment,
      id: 'preview',
    );

    final colors = context.appColors;

    // Fall back to a plain link when decoding fails or Smart Web Links are off.
    if (!smartWebLinks || block == null) {
      final label = title.trim().isNotEmpty ? title.trim() : url;
      final isWeb = url.startsWith('http://') || url.startsWith('https://');
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4.0),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Flexible(
              child: InkWell(
                onTap: () => onTapLink?.call(label, url, ''),
                child: Text(
                  label,
                  style: AppTypography.bodySmall.copyWith(
                    color: colors.accent,
                    decoration: TextDecoration.underline,
                    decorationColor: colors.accent.withValues(alpha: 0.5),
                  ),
                ),
              ),
            ),
            if (isWeb && onEnhanceLink != null)
              LinkEnhanceButton(
                url: url,
                titleFetcher: titleFetcher,
                onEnhanced: (newTitle) async {
                  onEnhanceLink?.call(url, newTitle);
                },
              ),
          ],
        ),
      );
    }

    return LinkPreviewCard(block: block, readOnly: true);
  }
}

/// Builds inline hyperlinks with an adjacent [LinkEnhanceButton] when enhancement
/// is interactive (e.g. preview mode with markdown change callback).
class WebLinkElementBuilder extends MarkdownElementBuilder {
  WebLinkElementBuilder({
    required this.colors,
    this.onTapLink,
    this.onEnhanceLink,
    this.titleFetcher,
  });

  final AppColors colors;
  final MarkdownTapLinkCallback? onTapLink;
  final void Function(String url, String newTitle)? onEnhanceLink;
  final LinkTitleFetcher? titleFetcher;

  @override
  Widget? visitElementAfterWithContext(
    BuildContext context,
    md.Element element,
    TextStyle? preferredStyle,
    TextStyle? parentStyle,
  ) {
    final href = element.attributes['href'] ?? '';
    final text = element.textContent;
    final isWeb = href.startsWith('http://') || href.startsWith('https://');

    if (!isWeb || onEnhanceLink == null) {
      return null;
    }

    final linkStyle = preferredStyle ??
        parentStyle?.copyWith(
          color: colors.accent,
          decoration: TextDecoration.underline,
          decorationColor: colors.accent.withValues(alpha: 0.5),
        ) ??
        TextStyle(
          color: colors.accent,
          decoration: TextDecoration.underline,
        );

    return InkWell(
      onTap: () => onTapLink?.call(text, href, ''),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Flexible(
            child: Text(
              text,
              style: linkStyle,
            ),
          ),
          LinkEnhanceButton(
            url: href,
            titleFetcher: titleFetcher,
            onEnhanced: (newTitle) async {
              onEnhanceLink?.call(href, newTitle);
            },
          ),
        ],
      ),
    );
  }
}



