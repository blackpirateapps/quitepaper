import '../domain/task_metadata.dart';
import 'package:uuid/uuid.dart';
import '../../../core/audio/application/audio_transcript_markdown_helper.dart';
import '../../../core/uri/quiet_paper_uri.dart';
import '../domain/document_selection.dart';
import '../domain/rich_block.dart';
import '../domain/rich_document.dart';
import '../domain/rich_inline.dart';
import '../domain/text_attributes.dart';
import 'link_preview_metadata.dart';
import 'markdown_table_parser.dart';

const _uuid = Uuid();

/// Dedicated parser compiling Markdown into an authoritative [RichDocument].
///
/// Designed specifically for entering Visual mode and initializing the visual model.
/// Does not depend on editor controller state, Flutter widgets, or BuildContext.
class RichDocumentParser {
  const RichDocumentParser();

  static const _tableParser = MarkdownTableParser();

  /// Parses the canonical Markdown [source] into a structured [RichDocument].
  RichDocument parse(String source) => _parse(_normalizeLineEndings(source));

  /// Parses Markdown and maps a source caret to the nearest editable block.
  (RichDocument, RichDocumentPosition?) parseWithCaret(String source, int offset) {
    final normalized = _normalizeLineEndings(source);
    final caret = _normalizeLineEndings(
      source.substring(0, offset.clamp(0, source.length)),
    ).length;
    final lineOffsets = [0, for (final newline in '\n'.allMatches(normalized)) newline.end];
    RichDocumentPosition? position;
    var bestDistance = normalized.length + 1;
    final document = _parse(normalized, onBlock: (block, index, first, last, text, prefix) {
      if (!block.isTextBlock && block is! CodeBlock) return;
      final start = lineOffsets[first];
      final end = last + 1 < lineOffsets.length ? lineOffsets[last + 1] - 1 : normalized.length;
      final closest = caret.clamp(start, end);
      final distance = (closest - caret).abs();
      if (distance >= bestDistance) return;
      bestDistance = distance;
      var innerOffset = 0;
      if (block is CodeBlock && first + 1 < lineOffsets.length) {
        innerOffset = (closest - lineOffsets[first + 1]).clamp(0, block.code.length);
      } else if (text != null) {
        final rawOffset = closest - start - prefix;
        if (rawOffset >= text.length) {
          innerOffset = block.plainText.length;
        } else if (rawOffset > 0) {
          final offsets = <int>[];
          parseInlines(text, sourceOffsets: offsets);
          innerOffset = offsets.takeWhile((offset) => offset < rawOffset).length;
        }
      }
      position = RichDocumentPosition(blockIndex: index, blockId: block.id, offset: innerOffset);
    });
    return (document, position);
  }

  static String _normalizeLineEndings(String source) =>
      source.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

  RichDocument _parse(String source, {_SourceBlockCallback? onBlock}) {
    if (source.isEmpty) {
      return RichDocument.empty();
    }

    final rawLines = source.split('\n');
    final blocks = <RichBlock>[];

    var i = 0;
    while (i < rawLines.length) {
      final firstLine = i;
      final line = rawLines[i];
      void addBlock(RichBlock block, {int? lastLine, String? inlineText, int prefix = 0}) {
        onBlock?.call(block, blocks.length, firstLine, lastLine ?? firstLine, inlineText, prefix);
        blocks.add(block);
      }

      // 1. Fenced Code Block: ```lang ... ```
      if (line.trimLeft().startsWith('```') || line.trimLeft().startsWith('~~~')) {
        final fence = line.trimLeft().substring(0, 3);
        final lang = line.trimLeft().substring(3).trim();
        final codeLines = <String>[];
        i++;
        while (i < rawLines.length) {
          if (rawLines[i].trimLeft().startsWith(fence)) {
            i++;
            break;
          }
          codeLines.add(rawLines[i]);
          i++;
        }
        addBlock(CodeBlock(
          id: _uuid.v4(),
          language: lang,
          code: codeLines.join('\n'),
        ), lastLine: i - 1);
        continue;
      }

      // 2. Markdown Table
      if (_isTableLine(line)) {
        // Collect candidate table lines
        final tableLines = <String>[];
        var tableIndex = i;
        while (tableIndex < rawLines.length && _isTableLine(rawLines[tableIndex])) {
          tableLines.add(rawLines[tableIndex]);
          tableIndex++;
        }

        final tableCandidate = tableLines.join('\n');
        final tables = _tableParser.findTables(tableCandidate);
        if (tables.isNotEmpty && tables.first.columnCount > 0) {
          blocks.add(TableBlock(
            id: _uuid.v4(),
            table: tables.first,
          ));
          i = tableIndex;
          continue;
        }
      }

      // 3. Horizontal Rule (---, ***, ___)
      if (_isHorizontalRule(line)) {
        blocks.add(HorizontalRuleBlock.create(_uuid.v4()));
        i++;
        continue;
      }

      // 4. Standalone Image: ![alt](url "title")
      final standaloneImage = _parseStandaloneImage(line);
      if (standaloneImage != null) {
        blocks.add(standaloneImage);
        i++;
        continue;
      }

      // 4b. Standalone Attachment: [name](qp://document/<uuid>) or [name](qp://asset/<uuid>)
      // Link-form qp:// references on their own line promote to card blocks.
      // Inline links inside a larger paragraph remain regular inline links.
      final standaloneAttachment = _parseStandaloneAttachment(line);
      if (standaloneAttachment != null) {
        final parsedAudio = AudioTranscriptMarkdownHelper.parseAudioLink(line);
        if (parsedAudio != null && parsedAudio.hasTranscriptParam) {
          final transcriptLines = <String>[];
          while (i + 1 < rawLines.length) {
            final nextLine = rawLines[i + 1];
            final trimmed = nextLine.trim();
            if (trimmed.startsWith('>')) {
              var quoteContent = trimmed.substring(1);
              if (quoteContent.startsWith(' ')) {
                quoteContent = quoteContent.substring(1);
              }
              transcriptLines.add(quoteContent);
              i++;
            } else {
              break;
            }
          }
          final text = transcriptLines.join('\n').trim();
          blocks.add(standaloneAttachment.copyWith(
            transcript: text.isNotEmpty ? text : null,
            transcriptLanguage: parsedAudio.language,
            isTranscriptEdited: parsedAudio.isEdited,
          ));
        } else {
          blocks.add(standaloneAttachment);
        }
        i++;
        continue;
      }

      // 4c. Baked Link Preview card: a standalone `[Title](https://…)` link
      // immediately followed by a `qp-link-preview` sentinel comment promotes
      // to a card block, consuming both lines. If decode fails (e.g. the line
      // is not an https link), neither line is consumed here: the link falls
      // through to the inline-link paragraph path and the orphan sentinel is
      // dropped defensively below.
      if (i + 1 < rawLines.length && isLinkPreviewComment(rawLines[i + 1])) {
        final linkPreview = decodeLinkPreview(
          linkLine: line,
          commentLine: rawLines[i + 1],
          id: _uuid.v4(),
        );
        if (linkPreview != null) {
          blocks.add(linkPreview);
          i += 2;
          continue;
        }
      }

      // 4d. Stray link-preview sentinel not preceded by a matched link line:
      // drop it so a baked comment never renders as visible paragraph text.
      if (isLinkPreviewComment(line)) {
        i++;
        continue;
      }

      // 5. Heading: # to ######
      final headingMatch = RegExp(r'^(#{1,6})\s+(.*)$').firstMatch(line);
      if (headingMatch != null) {
        final level = headingMatch.group(1)!.length;
        final text = headingMatch.group(2) ?? '';
        addBlock(HeadingBlock(
          id: _uuid.v4(),
          level: level,
          spans: parseInlines(text),
        ), inlineText: text, prefix: line.length - text.length);
        i++;
        continue;
      }

      // 6. Checklist Item: - [ ] Task or - [x] Task
      final checklistMatch = RegExp(
        r'^([ \t]*(?:>[ \t]*)*(?:[-*+]|\d+[.)])[ \t]+)\[([ xX])\]([ \t]*.*)$',
      ).firstMatch(line);
      if (checklistMatch != null) {
        final isChecked = checklistMatch.group(2)!.toLowerCase() == 'x';
        final rawText = checklistMatch.group(3) ?? '';
        final task = TaskMetadata.parseTerminal(rawText);
        final text = task.text.trimLeft();
        addBlock(ChecklistItemBlock(
          id: _uuid.v4(),
          indent:
                RegExp(
                  r'^[ \t]*',
                ).firstMatch(line)![0]!.replaceAll('\t', '    ').length ~/
                2,
            isChecked: isChecked,
            taskData: task.metadata?.toJson(),
            markdownPrefix:
                RegExp(r'^[ \t]*[-*+] $').hasMatch(checklistMatch.group(1)!)
                ? null
                : checklistMatch.group(1),
            spans: parseInlines(text),
        ), inlineText: text, prefix: line.length - rawText.trimLeft().length);
        i++;
        continue;
      }

      // 7. Bulleted List Item: - Item, * Item, + Item
      final bulletMatch = RegExp(r'^(\s*)[-*+]\s+(.*)$').firstMatch(line);
      if (bulletMatch != null) {
        final indentStr = bulletMatch.group(1) ?? '';
        final indent = (indentStr.length / 2).floor();
        final text = bulletMatch.group(2) ?? '';
        addBlock(BulletedListItemBlock(
          id: _uuid.v4(),
          indent: indent,
          spans: parseInlines(text),
        ), inlineText: text, prefix: line.length - text.length);
        i++;
        continue;
      }

      // 8. Ordered List Item: 1. Item
      final orderedMatch = RegExp(r'^(\s*)(\d+)\.\s+(.*)$').firstMatch(line);
      if (orderedMatch != null) {
        final indentStr = orderedMatch.group(1) ?? '';
        final indent = (indentStr.length / 2).floor();
        final order = int.tryParse(orderedMatch.group(2) ?? '1') ?? 1;
        final text = orderedMatch.group(3) ?? '';
        addBlock(OrderedListItemBlock(
          id: _uuid.v4(),
          order: order,
          indent: indent,
          spans: parseInlines(text),
        ), inlineText: text, prefix: line.length - text.length);
        i++;
        continue;
      }

      // 9. Blockquote: > Quote
      final quoteMatch = RegExp(r'^>\s?(.*)$').firstMatch(line);
      if (quoteMatch != null) {
        final text = quoteMatch.group(1) ?? '';
        addBlock(QuoteBlock(
          id: _uuid.v4(),
          spans: parseInlines(text),
        ), inlineText: text, prefix: line.length - text.length);
        i++;
        continue;
      }

      // 10. Standard Paragraph (including empty line)
      addBlock(ParagraphBlock(
        id: _uuid.v4(),
        spans: parseInlines(line),
      ), inlineText: line);
      i++;
    }

    if (blocks.isEmpty) {
      return RichDocument.empty();
    }

    return RichDocument(blocks: blocks);
  }

  /// Parses inline formatting into a list of [RichInlineSpan] with [TextAttributes].
  static List<RichInlineSpan> parseInlines(String text, {List<int>? sourceOffsets}) {
    if (text.isEmpty) {
      return const [RichInlineSpan(text: '')];
    }

    final literals = <String, String>{};
    // Use placeholders absent from this source so escaped delimiters cannot be
    // interpreted by the inline matchers. Restore them in the resulting spans.
    var next = 0xe000;
    final used = text.runes.toSet();
    final protectedOffsets = sourceOffsets == null ? null : <int>[];
    var lastSourceEnd = 0;
    void addOffsetsBefore(int end) {
      if (protectedOffsets == null) return;
      for (var offset = lastSourceEnd; offset < end; offset++) {
        protectedOffsets.add(offset);
      }
    }

    final protected = text.replaceAllMapped(
      RegExp(r'''\\([!"#$%&'()*+,\-./:;<=>?@\[\]\\^_`{|}~])'''),
      (match) {
        while (used.contains(next)) {
          next++;
        }
        final key = String.fromCharCode(next++);
        literals[key] = match[1]!;
        if (protectedOffsets != null) {
          addOffsetsBefore(match.start);
          protectedOffsets.addAll(List.filled(key.length, match.end - 1));
          lastSourceEnd = match.end;
        }
        return key;
      },
    );
    addOffsetsBefore(text.length);
    final spans = <RichInlineSpan>[];
    _parseInlineRange(
      protected,
      0,
      protected.length, TextAttributes.none, spans,
      onText: protectedOffsets == null ? null : (start, end) {
        for (var index = start; index < end; index++) {
          final offset = protectedOffsets[index];
          if (sourceOffsets!.isEmpty || sourceOffsets.last != offset) {
            sourceOffsets.add(offset);
          }
        }
      },
    );
    return spans.map((span) => span.copyWith(text: span.text.runes.map((r) => literals[String.fromCharCode(r)] ?? String.fromCharCode(r)).join())).toList().normalized();
  }

  static void _parseInlineRange(
    String text,
    int start,
    int end,
    TextAttributes currentAttr,
    List<RichInlineSpan> output, {
    void Function(int start, int end)? onText,
  }) {
    var cursor = start;

    while (cursor < end) {
      // Find the next syntax match
      _InlineMatch? earliestMatch;

      // Check all supported inline syntaxes
      for (final matcher in _inlineMatchers) {
        final match = matcher(text, cursor, end);
        if (match != null) {
          if (earliestMatch == null || match.start < earliestMatch.start) {
            earliestMatch = match;
          }
        }
      }

      if (earliestMatch == null) {
        // No more markup in range: emit remainder as text
        if (cursor < end) {
          output.add(RichInlineSpan(
            text: text.substring(cursor, end),
            attributes: currentAttr,
          ));
          onText?.call(cursor, end);
        }
        break;
      }

      // Emit plain text preceding the match
      if (earliestMatch.start > cursor) {
        output.add(RichInlineSpan(
          text: text.substring(cursor, earliestMatch.start),
          attributes: currentAttr,
        ));
        onText?.call(cursor, earliestMatch.start);
      }

      // Apply match attributes
      final newAttr = currentAttr.merge(earliestMatch.attributes);

      if (earliestMatch.isAtomic) {
        // Atomic text (e.g. inline code or link label where inner parsing is literal)
        output.add(RichInlineSpan(
          text: earliestMatch.content,
          attributes: newAttr,
        ));
        onText?.call(earliestMatch.contentStart, earliestMatch.contentEnd);
      } else {
        // Nested inline parsing inside the matched content
        _parseInlineRange(
          text,
          earliestMatch.contentStart,
          earliestMatch.contentEnd,
          newAttr,
          output,
          onText: onText,
        );
      }

      cursor = earliestMatch.end;
    }
  }

  static bool _isTableLine(String line) {
    final trimmed = line.trim();
    return trimmed.startsWith('|') && trimmed.endsWith('|') && trimmed.length >= 2;
  }

  static bool _isHorizontalRule(String line) {
    final trimmed = line.trim();
    return RegExp(r'^(?:---|\*\*\*|___)$').hasMatch(trimmed);
  }

  static ImageBlock? _parseStandaloneImage(String line) {
    final trimmed = line.trim();
    final match = RegExp(r'^!\[([^\]]*)\]\(([^)\s]+)(?:\s+"([^"]*)")?\)$').firstMatch(trimmed);
    if (match != null) {
      return ImageBlock(
        id: _uuid.v4(),
        alt: match.group(1) ?? '',
        url: match.group(2) ?? '',
        title: match.group(3),
      );
    }
    return null;
  }

  /// Promotes a line that is exactly a single Markdown link to a Quiet Paper
  /// resource (`qp://document/<uuid>` or `qp://asset/<uuid>`) into an
  /// [AttachmentBlock]. Returns null for non-qp links or inline links, which
  /// stay as regular inline link spans within their paragraph.
  static AttachmentBlock? _parseStandaloneAttachment(String line) {
    final trimmed = line.trim();
    final match = RegExp(r'^\[([^\]]*)\]\(([^)\s]+)(?:\s+"[^"]*")?\)$').firstMatch(trimmed);
    if (match == null) {
      return null;
    }
    final name = match.group(1) ?? '';
    final uri = match.group(2) ?? '';
    final parsed = QuietPaperUri.tryParse(uri);
    if (parsed == null) {
      return null;
    }
    final cleanUri = QuietPaperUri(
      resourceType: parsed.resourceType,
      resourceId: parsed.resourceId,
    ).toUriString();
    if (parsed.isDocument) {
      return AttachmentBlock(
        id: _uuid.v4(),
        uri: cleanUri,
        name: name,
        kind: AttachmentBlockKind.document,
      );
    }
    if (parsed.isAsset) {
      return AttachmentBlock(
        id: _uuid.v4(),
        uri: cleanUri,
        name: name,
        kind: AttachmentBlockKind.file,
      );
    }
    return null;
  }

  static final List<_InlineMatcher> _inlineMatchers = [
    // Inline code: `code`
    (text, start, end) {
      final match = RegExp(r'`([^`\n]+)`').allMatches(text, start).firstOrNull;
      if (match != null && match.end <= end) {
        return _InlineMatch(
          start: match.start,
          end: match.end,
          contentStart: match.start + 1,
          contentEnd: match.end - 1,
          content: match.group(1)!,
          attributes: const TextAttributes(isCode: true),
          isAtomic: true,
        );
      }
      return null;
    },

    // Note link: [[Title]]
    (text, start, end) {
      final match = RegExp(r'\[\[([^\]\n]+)\]\]').allMatches(text, start).firstOrNull;
      if (match != null && match.end <= end) {
        final target = match.group(1)!;
        return _InlineMatch(
          start: match.start,
          end: match.end,
          contentStart: match.start + 2,
          contentEnd: match.end - 2,
          content: target,
          attributes: TextAttributes(noteLinkTarget: target),
          isAtomic: true,
        );
      }
      return null;
    },

    // External link: [text](url)
    (text, start, end) {
      final match = RegExp(r'\[([^\]\n]+)\]\(([^)\s]+)(?:\s+"([^"]*)")?\)').allMatches(text, start).firstOrNull;
      if (match != null && match.end <= end) {
        final label = match.group(1)!;
        final url = match.group(2)!;
        final title = match.group(3);
        return _InlineMatch(
          start: match.start,
          end: match.end,
          contentStart: match.start + 1,
          contentEnd: match.start + 1 + label.length,
          content: label,
          attributes: TextAttributes(linkUrl: url, linkTitle: title),
          isAtomic: false,
        );
      }
      return null;
    },

    // Bold + Italic: ***text*** or ___text___
    (text, start, end) {
      final match = RegExp(r'(\*\*\*|___)(.+?)\1').allMatches(text, start).firstOrNull;
      if (match != null && match.end <= end) {
        final delim = match.group(1)!.length;
        return _InlineMatch(
          start: match.start,
          end: match.end,
          contentStart: match.start + delim,
          contentEnd: match.end - delim,
          content: match.group(2)!,
          attributes: const TextAttributes(isBold: true, isItalic: true),
          isAtomic: false,
        );
      }
      return null;
    },

    // Bold: **text** or __text__
    (text, start, end) {
      final match = RegExp(r'(\*\*|__)(.+?)\1').allMatches(text, start).firstOrNull;
      if (match != null && match.end <= end) {
        final delim = match.group(1)!.length;
        return _InlineMatch(
          start: match.start,
          end: match.end,
          contentStart: match.start + delim,
          contentEnd: match.end - delim,
          content: match.group(2)!,
          attributes: const TextAttributes(isBold: true),
          isAtomic: false,
        );
      }
      return null;
    },

    // Italic: *text* or _text_
    (text, start, end) {
      final match = RegExp(r'(\*|_)([^*\n_]+?)\1').allMatches(text, start).firstOrNull;
      if (match != null && match.end <= end) {
        return _InlineMatch(
          start: match.start,
          end: match.end,
          contentStart: match.start + 1,
          contentEnd: match.end - 1,
          content: match.group(2)!,
          attributes: const TextAttributes(isItalic: true),
          isAtomic: false,
        );
      }
      return null;
    },

    // Strikethrough: ~~text~~
    (text, start, end) {
      final match = RegExp(r'~~([^~\n]+?)~~').allMatches(text, start).firstOrNull;
      if (match != null && match.end <= end) {
        return _InlineMatch(
          start: match.start,
          end: match.end,
          contentStart: match.start + 2,
          contentEnd: match.end - 2,
          content: match.group(1)!,
          attributes: const TextAttributes(isStrike: true),
          isAtomic: false,
        );
      }
      return null;
    },

    // Highlight: ==text==
    (text, start, end) {
      final match = RegExp(r'==([^=\n]+?)==').allMatches(text, start).firstOrNull;
      if (match != null && match.end <= end) {
        return _InlineMatch(
          start: match.start,
          end: match.end,
          contentStart: match.start + 2,
          contentEnd: match.end - 2,
          content: match.group(1)!,
          attributes: const TextAttributes(isHighlight: true),
          isAtomic: false,
        );
      }
      return null;
    },

    // Tag: #tag (word boundary or space, not heading)
    (text, start, end) {
      final match = RegExp(r'(?:^|(?<=\s))#([a-zA-Z0-9_\-]+)').allMatches(text, start).firstOrNull;
      if (match != null && match.end <= end) {
        final tagName = match.group(1)!;
        return _InlineMatch(
          start: match.start,
          end: match.end,
          contentStart: match.start,
          contentEnd: match.end,
          content: match.group(0)!,
          attributes: TextAttributes(tag: tagName),
          isAtomic: true,
        );
      }
      return null;
    },
  ];
}

typedef _InlineMatcher = _InlineMatch? Function(String text, int start, int end);
typedef _SourceBlockCallback = void Function(
  RichBlock block, int index, int firstLine, int lastLine, String? inlineText, int prefix,
);

class _InlineMatch {
  final int start;
  final int end;
  final int contentStart;
  final int contentEnd;
  final String content;
  final TextAttributes attributes;
  final bool isAtomic;

  const _InlineMatch({
    required this.start,
    required this.end,
    required this.contentStart,
    required this.contentEnd,
    required this.content,
    required this.attributes,
    required this.isAtomic,
  });
}
