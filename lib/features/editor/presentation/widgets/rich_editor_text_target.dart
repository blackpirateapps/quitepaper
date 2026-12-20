import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../application/rich_document_controller.dart';
import '../../domain/document_selection.dart';

/// A text field's layout and its mapping to the Visual document.
class RichEditorTextTarget {
  const RichEditorTextTarget({
    required this.key,
    required this.focusNode,
    required this.firstBlock,
    required this.lastBlock,
    required this.toDocument,
    required this.toField,
  });

  factory RichEditorTextTarget.single({
    required GlobalKey key,
    required FocusNode focusNode,
    required int blockIndex,
    required String blockId,
  }) =>
      RichEditorTextTarget(
        key: key,
        focusNode: focusNode,
        firstBlock: blockIndex,
        lastBlock: blockIndex,
        toDocument: (offset) => RichDocumentPosition(
          blockIndex: blockIndex,
          blockId: blockId,
          offset: offset,
        ),
        toField: (position) => position.blockId == blockId ? position.offset : null,
      );

  final GlobalKey key;
  final FocusNode focusNode;
  final int firstBlock;
  final int lastBlock;
  final RichDocumentPosition? Function(int) toDocument;
  final int? Function(RichDocumentPosition) toField;

  RenderEditable? get editable {
    RenderEditable? result;
    void visit(RenderObject object) {
      if (result != null) return;
      if (object is RenderEditable) {
        result = object;
      } else {
        object.visitChildren(visit);
      }
    }

    final root = key.currentContext?.findRenderObject();
    if (root != null) visit(root);
    return result;
  }
}

/// Routes an IME edit through the document while a cross-field selection is active.
TextInputFormatter replaceRichDocumentSelection(RichDocumentController controller) =>
    TextInputFormatter.withFunction((oldValue, newValue) {
      if (!controller.hasDocumentSelection || oldValue.text == newValue.text) {
        return newValue;
      }
      final oldText = oldValue.text;
      final newText = newValue.text;
      final nativeRange = oldValue.selection;
      var start = 0;
      final leftLimit = nativeRange.isValid ? nativeRange.start : oldText.length;
      while (start < leftLimit && start < newText.length &&
          oldText.codeUnitAt(start) == newText.codeUnitAt(start)) {
        start++;
      }
      var oldEnd = oldText.length;
      var newEnd = newText.length;
      final rightLimit = nativeRange.isValid ? nativeRange.end : start;
      while (oldEnd > rightLimit && oldEnd > start && newEnd > start &&
          oldText.codeUnitAt(oldEnd - 1) == newText.codeUnitAt(newEnd - 1)) {
        oldEnd--;
        newEnd--;
      }
      final replacement = newText.substring(start, newEnd);
      final selection = controller.selection;
      scheduleMicrotask(() {
        if (controller.selection == selection) {
          controller.replaceDocumentSelectionText(replacement);
        }
      });
      return oldValue;
    });
