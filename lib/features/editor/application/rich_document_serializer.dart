import '../../../core/audio/application/audio_transcript_markdown_helper.dart';
import '../domain/document_selection.dart';
import '../domain/markdown_table.dart';
import '../domain/markdown_table_alignment.dart';
import '../domain/rich_block.dart';
import '../domain/rich_document.dart';
import '../domain/rich_inline.dart';
import 'link_preview_metadata.dart';

/// Dedicated serializer compiling an authoritative [RichDocument] into canonical Markdown.
///
/// Deterministic and idempotent: equivalent document models produce consistent Markdown.
/// Does not leak editor-local state, internal block IDs, or UI metadata into Markdown output.
class RichDocumentSerializer {
  const RichDocumentSerializer();

  /// Serializes [document] into canonical Markdown text.
  String serialize(RichDocument document) {
    if (document.blocks.isEmpty) {
      return '';
    }

    final buffer = StringBuffer();

    for (var i = 0; i < document.blocks.length; i++) {
      final block = document.blocks[i];
      final serializedBlock = _serializeBlock(block);
      buffer.write(serializedBlock);

      if (i < document.blocks.length - 1) {
        buffer.write('\n');
      }
    }

    return buffer.toString();
  }

  String _serializeBlock(RichBlock block) {
    if (block.isTextBlock) {
      final task = block is ChecklistItemBlock ? block.taskMetadata : null;
      final text = serializeInlines(
        block.spans, escapeLiteral: task != null,
      );
      return '${_textPrefix(block)}$text${task?.comment ?? ''}';
    }

    if (block is CodeBlock) {
      final code = block.code;
      final codeNormalized = code.endsWith('\n') ? code : '$code\n';
      return '${_textPrefix(block)}$codeNormalized```';
    }

    if (block is HorizontalRuleBlock) {
      return '---';
    }

    if (block is ImageBlock) {
      final titleAttr = block.title != null && block.title!.isNotEmpty
          ? ' "${block.title}"'
          : '';
      return '![${block.alt}](${block.url}$titleAttr)';
    }

    if (block is AttachmentBlock) {
      // Link form (no leading `!`): keeps documents and generic files
      // byte-compatible with the Markdown preview and the other editors.
      return AudioTranscriptMarkdownHelper.serializeAudioMarkdown(
        displayText: block.name,
        uri: block.uri,
        transcript: block.transcript,
        language: block.transcriptLanguage,
        isEdited: block.isTranscriptEdited,
      );
    }

    if (block is LinkPreviewBlock) {
      // Visible Markdown link followed by a sentinel comment carrying the baked
      // metadata. The outer `serialize` loop joins blocks with a single `\n`,
      // so the embedded `\n` keeps the comment adjacent to its link line.
      return '[${block.title}](${block.url})\n${encodeLinkPreviewComment(block)}';
    }

    if (block is TableBlock) {
      return formatTable(block.table);
    }

    return block.plainText;
  }

  static String _textPrefix(RichBlock block) => switch (block) {
    HeadingBlock() => '${'#' * block.level} ',
    ChecklistItemBlock() =>
      '${block.markdownPrefix ?? '${'  ' * block.indent}- '}[${block.isChecked ? 'x' : ' '}] ',
    BulletedListItemBlock() => '${'  ' * block.indent}- ',
    OrderedListItemBlock() => '${'  ' * block.indent}${block.order}. ',
    QuoteBlock() => '> ',
    CodeBlock() => '```${block.language.trim()}\n',
    _ => '',
  };

  /// Maps a Visual caret to its position in this serializer's Markdown.
  int sourceOffsetForPosition(RichDocument document, RichDocumentPosition position) {
    if (document.blocks.isEmpty) return 0;
    final blockIndex = position.blockIndex.clamp(0, document.blocks.length - 1);
    var sourceOffset = 0;
    for (var index = 0; index < blockIndex; index++) {
      sourceOffset += _serializeBlock(document.blocks[index]).length + 1;
    }
    final block = document.blocks[blockIndex];
    sourceOffset += _textPrefix(block).length;
    var remaining = position.offset.clamp(0, block.plainText.length);
    if (block is CodeBlock) return sourceOffset + remaining;
    final escapeLiteral = block is ChecklistItemBlock && block.taskMetadata != null;
    for (final span in block.spans) {
      final serialized = _serializeSpan(span, escapeLiteral: escapeLiteral);
      if (remaining <= span.length) {
        final prefix = span.text.substring(0, remaining);
        final textOffset = serialized.escaped ? _escapeInlineText(prefix).length : remaining;
        return sourceOffset + serialized.textStart + textOffset;
      }
      sourceOffset += serialized.markdown.length;
      remaining -= span.length;
    }
    return sourceOffset;
  }

  /// Serializes a list of [RichInlineSpan] with [TextAttributes] to formatted Markdown.
  static String serializeInlines(List<RichInlineSpan> spans, {
    bool escapeLiteral = false,
  }) {
    final buffer = StringBuffer();
    for (final span in spans) {
      buffer.write(_serializeSpan(span, escapeLiteral: escapeLiteral).markdown);
    }
    return buffer.toString();
  }

  static String _escapeInlineText(String text) =>
      text.replaceAllMapped(RegExp(r'[\\`*_{}\[\]<>|~$]'), (m) => '\\${m[0]}');

  static ({String markdown, int textStart, bool escaped}) _serializeSpan(RichInlineSpan span, {
    bool escapeLiteral = false,
  }) {
    final attr = span.attributes;
    final escaped = escapeLiteral && !attr.isCode && !attr.hasNoteLink && !attr.hasLink;
    var text = escaped ? _escapeInlineText(span.text) : span.text;
    var textStart = 0;
    void wrap(String prefix, String suffix) {
      text = '$prefix$text$suffix';
      textStart += prefix.length;
    }

    if (attr.isEmpty || text.isEmpty) {
      return (markdown: text, textStart: textStart, escaped: escaped);
    }

    // 1. Inline code: literal delimiters
    if (attr.isCode) {
      return (markdown: '`$text`', textStart: 1, escaped: escaped);
    }

    // 2. Note Link: [[Target]]
    if (attr.hasNoteLink) {
      return (markdown: '[[$text]]', textStart: 2, escaped: escaped);
    }

    // 3. Tag: #tag
    if (attr.hasTag) {
      if (!text.startsWith('#')) wrap('#', '');
      return (markdown: text, textStart: textStart, escaped: escaped);
    }

    // 4. External link: [text](url)
    if (attr.hasLink) {
      final titleAttr = attr.linkTitle != null && attr.linkTitle!.isNotEmpty
          ? ' "${attr.linkTitle}"'
          : '';
      wrap('[', '](${attr.linkUrl}$titleAttr)');
    }

    // 5. Highlight: ==text==
    if (attr.isHighlight) {
      wrap('==', '==');
    }

    // 6. Strikethrough: ~~text~~
    if (attr.isStrike) {
      wrap('~~', '~~');
    }

    // 7. Bold & Italic composability
    if (attr.isBold && attr.isItalic) {
      wrap('***', '***');
    } else if (attr.isBold) {
      wrap('**', '**');
    } else if (attr.isItalic) {
      wrap('*', '*');
    }

    return (markdown: text, textStart: textStart, escaped: escaped);
  }

  /// Formats a [MarkdownTable] data model into canonical Markdown pipe table text.
  static String formatTable(MarkdownTable table) {
    final sb = StringBuffer();
    // Header row
    final headerCells = table.headerRow.cells.map((c) => ' ${c.trimmedText} ').join('|');
    sb.writeln('|$headerCells|');
    // Delimiter row with alignments
    final delimCells = List.generate(table.columnCount, (col) {
      final align = table.getAlignment(col);
      switch (align) {
        case MarkdownTableAlignment.left:
          return ' :--- ';
        case MarkdownTableAlignment.right:
          return ' ---: ';
        case MarkdownTableAlignment.center:
          return ' :---: ';
        case MarkdownTableAlignment.none:
          return ' --- ';
      }
    }).join('|');
    sb.writeln('|$delimCells|');
    // Body rows
    for (var r = 0; r < table.bodyRows.length; r++) {
      final row = table.bodyRows[r];
      final bodyCells = row.cells.map((c) => ' ${c.trimmedText} ').join('|');
      sb.write('|$bodyCells|');
      if (r < table.bodyRows.length - 1) {
        sb.writeln();
      }
    }
    return sb.toString();
  }
}
