# Visual editor audit against Typora

December 15, 2026 · Quiet Paper `b91353a` · Linux desktop

## Scope and method

Tested the Notes editor with **Editor style (Visual)** selected. The audit used the stock Linux build for the Notes workspace smoke test and the production `EditorScreen` in an isolated GTK runner for repeatable fixtures and state inspection. Both ran in Xvfb windows. Keyboard, mouse and clipboard operations used the native X11 input path. The fixture runner used separate preferences and a temporary SQLite notebook. It recorded the active editable field, the rich document, its Markdown projection and the saved note, then reopened selected notes from the repository. Desktop workspace and fixture runs used synthetic data.

The Typora comparison uses its published Linux shortcuts and editing behavior. Tested the Visual-to-Markdown transition only where it affected a Visual editing workflow. Coverage is limited to Linux X11, English keyboard input and the clipboard scenarios below. Native Wayland, non-Latin IME composition, mobile, screen readers and cloud sync were outside this run. [Typora Quick Start](https://support.typora.io/Quick-Start/) · [Typora shortcut keys](https://support.typora.io/Shortcut-Keys/)

## Confirmed bugs

### VE-07 · Critical · Replace All can erase visible note text by editing internal storage keys

**Fixed** in `46cb9fd`. Visual Find and Replace searches editable content and updates the rich document without rewriting its JSON.

1. Open a Visual note with `Before **alpha**`, `- [ ] task` and `Tail` as separate Markdown blocks. Make a body edit, wait for autosave and reopen the note so it loads from the saved rich document.
2. With the body focused, press `Ctrl+H`. Search for `spans`, a word absent from the visible note. Leave **Replace with** empty.
3. Click **All** and reopen the note.

The counter shows `1/5` before replacement. The editor reports five replacements, clears all of the visible body text and leaves an empty checklist row. The text is still missing after reopening. The saved JSON has empty keys where the rich-text `spans` keys belonged. Text values remain under those keys, so the built-in renderer can no longer read them. Search and Replace should operate on user-visible text and preserve the document structure. The control case replacing a real word in prose and a checklist succeeded. [Before replacement](replace-hidden-key-before.png) · [After replacement](replace-hidden-key-after.png)

### VE-01 · High · Uncommitted table cell edits disappear on a source-mode switch

**Fixed.** Inline table edits update the rich document immediately, so they are included in autosave and in the Markdown source when switching modes.

1. Open a Visual note with the fixture below. Choose **Edit inline** on the table and move to `pear` with two `Tab` presses.
2. Replace `pear` with `plum`. Click in `Tail`, append ` prose` and wait for autosave.
3. Choose **More options → Edit Markdown**, then **More options → Edit Visually**.

```markdown
Before

| Fruit | Qty |
| --- | ---: |
| pear | 2 |

Tail
```

The cell shows `plum` with a caret during editing and still shows `plum` after focusing prose. The saved note retains `pear` while saving `Tail prose`. Switching to Markdown and back drops the inline draft and renders `pear`. Reopening from the database after the outside click independently reproduced the loss. Selecting **Done editing** before leaving the table persisted `plum` and survived reopen. The editor should commit the cell on a transition that discards its draft, or prompt before proceeding. [Draft beside the saved prose](table-outside-autosave.png)

### VE-02 · High · Select All and drag selection stop at structural blocks

**Fixed.** Select All covers the Visual body. Mouse dragging can extend a selection across fields, and copy, cut, delete and inline formatting use that range.

1. Create a note with `Before`, a divider and `After` on separate blocks.
2. Click `Before`, press `Ctrl+A`, then `Ctrl+C` and inspect the clipboard. Press `Backspace` to check the selected range.

The clipboard contained `Before\n`. Backspace removed the first segment and left the divider and `After`. Replacing the divider with a checklist or a fenced code block produced the same result. Dragging from `Before` through `After` selected only the first segment. The control note containing just `Before` and `After` copied both paragraphs and deleted both on Backspace. A body-wide selection is needed for routine copy, cut, delete and formatting in mixed notes. [Selection at a divider](select-divider-select.png)

### VE-03 · Medium · Arrow navigation stops at structural blocks

**Fixed.** Arrow navigation crosses field boundaries in both directions, enters editable checklist and code fields, and skips dividers.

Using the same three fixtures, click `Before`, press `End`, then `Down` and `Right`. Focus remains in the first prose field at its trailing boundary. Click the start of the field below the block and press `Up` and `Left`. Focus remains below. The divider, task and code fixtures all reproduced the boundary. A writer should be able to reach the next editable target by keyboard, including skipping over a non-editable divider.

### VE-04 · Medium · Find shows match counts without marking matches on the page

**Fixed.** Visual Find highlights matches in the live document, distinguishes the active match and scrolls it into view.

Search for `findme` in a Visual note containing `alpha **findme** beta` and `- [ ] task findme`. `Ctrl+F` reported `1/2` and advancing the match changed the counter. Both occurrences kept their existing styling. A newly typed `brandnew` in a separate paragraph also produced an accurate `1/1` count with no visible highlight. The document should show the matching text and distinguish the active match. [Search counter and unmarked result](find-newly-typed.png)

### VE-05 · Medium · Inserting a numbered item in the middle repeats the following number

**Fixed.** Enter renumbers following siblings in the same numbered list in both the Visual surface and the serialized Markdown.

Seed `1. one`, `2. two` and `3. three` on consecutive lines. Click `two`, press `End`, then `Enter` and type `middle`. Visual displays and serializes `1. one / 2. two / 3. middle / 3. three`. The following item should become `4. three`. Enter did continue the list and place the caret in the inserted row.

### VE-06 · Medium · Switching between Visual and Markdown resets the writing position

**Fixed.** The Visual and Markdown editors transfer the caret to the corresponding text position when switching modes.

In a note containing a heading, formatted first paragraph, `Second paragraph` and `Last paragraph`, place the caret at the end of `Second paragraph`. Choose **Edit Markdown**. The caret jumps to the end of `Last paragraph`. Choose **Edit Visually**. The caret jumps to the beginning of the heading. The heading, inline formatting and link stay intact through this round trip. The same text position should be retained across the switch where a corresponding position exists.

## Gaps against Typora

| Priority | Workflow | Observed Visual behavior and parity target |
| --- | --- | --- |
| High | Markdown that formats as you type | `**bold**`, `## Heading`, bullets, numbered items, tasks, blockquotes, backtick fences, `---` and a table header stayed as literal prose when typed and completed with the relevant key. Toolbar commands and the tested GTK clipboard paste create formatted blocks. Typora renders completed Markdown inline and recognizes block shortcuts during writing. Confirmed the heading case in the stock Notes workspace. [Stock window](stock-typed-heading.png) · [Typora Live Preview](https://support.typora.io/Quick-Start/) · [Markdown reference](https://support.typora.io/Markdown-Reference/) |
| High | Paragraphs and hard line breaks | Starting with `First`, pressing `Enter` or `Shift+Enter` and typing `Second` produced the same two paragraph blocks and the same Markdown, `First\nSecond`. The default Typora behavior creates separate Markdown paragraphs with `Enter` and a hard line break with `Shift+Enter`. This distinction matters when the note is rendered by standard Markdown tools. [Typora line breaks](https://support.typora.io/Line-Break/) |
| Medium | Keyboard-driven list nesting | `Tab` moved focus out of the numbered-list text field and `Shift+Tab` brought it back. The item stayed at its previous depth. The Markdown parser can load indented lists. Typora provides increase and decrease indent commands for list items. [Typora list shortcuts](https://support.typora.io/Shortcut-Keys/) |
| Medium | Fast source peek and source-mode shortcut | Visual has a menu switch. `Ctrl+/` left the note in Visual mode, and placing the caret in a formatted run did not expose its original markers. Typora supports a keyboard source toggle and reveals syntax at the edit point. [Typora shortcuts](https://support.typora.io/Shortcut-Keys/) · [Typora span editing](https://support.typora.io/Markdown-Reference/#span-elements) |
| Medium | Copy selection as Markdown | In a selection containing `**Alpha** and *beta*`, `Ctrl+C` put `Alpha and beta` on the clipboard. Typora’s Linux `Ctrl+Shift+C` command copies the markup. In Visual, the same shortcut changed the paragraph into a checklist. The editor has a whole-note copy action in its share menu. [Typora Copy and Paste](https://support.typora.io/Copy-and-Paste/) · [Typora shortcuts](https://support.typora.io/Shortcut-Keys/) |
| Medium | Math and diagrams rendered in the writing surface | The editor displayed `$x^2$` and a `$$` block as literal text. A toolbar-created Math block accepted `x^2` and survived reopening as a `math` code block, showing its source. A `mermaid` fence showed the diagram source in a code field. Typora supports live math and Mermaid previews. [Typora math](https://support.typora.io/Math/) · [Typora diagrams](https://support.typora.io/Draw-Diagrams-With-Markdown/) |
| Lower | Rendered footnote references | `[^1]` and its definition stayed as visible source in Visual. Typora displays linked superscripts and shows the footnote on hover. [Typora footnotes](https://support.typora.io/Markdown-Reference/#footnotes) |
| Medium | In-place image reference editing | An image with an absolute local path rendered and displayed its alt text and path. The exposed image action was **Remove Image**. The Visual block has no edit action for its alt text or Markdown destination. Typora allows editing the image source from the image. [Typora images](https://support.typora.io/Images/) |
| Lower | Heading outline and current-block focus | The stock note's focus control hides workspace sidebars. The Visual editor exposes no heading outline for jumping within the current note, and the focus control leaves all body text equally visible. Typora has a heading outline and a focus mode that dims surrounding content. [Typora outline](https://support.typora.io/Quick-Start/) · [Typora focus mode](https://support.typora.io/Focus-and-Typewriter-Mode/) |

## Verification

- `flutter analyze` passed with no issues. The focused run passed 186 existing unit and widget cases from the 12 files below. The name filter excluded Super Editor and Markdown-only behaviors from shared fixtures. The full Flutter suite was not run locally.
- Visual controls passed for keyboard bold, undo and redo, checklist continuation from a checked item, checkbox toggles, explicit table commit and reopen, and toolbar Math edit and reopen. Replacing visible text worked in both a Markdown-seeded and a rich-document note and survived reopening. Pasting Markdown from GTK produced a rendered heading, inline formatting, task, quote, code and table in one step and survived reopening. An existing raw Markdown heading, link and formatting survived the menu-driven Visual → Markdown → Visual round trip.
- A Unicode clipboard sample containing Bengali, accented Latin text and `👩🏽‍💻` was editable. A single Backspace removed the emoji grapheme, and the remaining text survived reopen. A 600-paragraph fixture accepted `Ctrl+End` and saved the final edit in Visual mode. The narrow-window fixture at 700 × 650 accepted and saved a prose edit beside the table and checklist.
- Clipboard interoperability varied in Xvfb. Paste succeeded from GTK and from a selection copied inside Quiet Paper. Publishing the same text through `xclip` with only the `UTF8_STRING` target gave a readable X11 selection but inserted nothing in this environment.

<details>
<summary>Focused test command</summary>

```sh
flutter test --no-pub \
  test/editor/visual_editor_stability_test.dart \
  test/editor/rich_text_editor_formattings_test.dart \
  test/editor/rich_document_parser_serializer_test.dart \
  test/editor/rich_document_controller_test.dart \
  test/editor/rich_text_in_memory_and_selection_test.dart \
  test/editor/rich_text_source_of_truth_test.dart \
  test/editor/rich_text_checklist_editor_test.dart \
  test/editor/rich_text_trailing_space_cursor_test.dart \
  test/editor/frontmatter_wysiwyg_preservation_test.dart \
  test/editor/wysiwyg_backspace_test.dart \
  test/editor/wysiwyg_autocomplete_test.dart \
  test/editor/dual_mode_editor_screen_test.dart \
  --name '^(?!.*Super Editor)(?!.*Tag autocomplete in Markdown mode)(?!.*Markdown toolbar history)(?!.*Markdown first code insertion)(?!.*Tests Markdown title submission).*' \
  --reporter expanded
```

</details>
