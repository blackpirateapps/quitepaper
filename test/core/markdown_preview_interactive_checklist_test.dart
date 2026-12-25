import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quitepaper/app/theme/app_theme.dart';
import 'package:quitepaper/core/markdown/markdown_preview.dart';
import 'package:quitepaper/features/editor/domain/task_metadata.dart';
import 'package:quitepaper/features/settings/application/settings_provider.dart';
import 'package:quitepaper/features/tags/domain/phosphor_icons.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Widget buildPreviewTestWidget({
    required String markdownData,
    ValueChanged<String>? onMarkdownChanged,
    bool? interactiveChecklists,
    bool shrinkWrap = false,
    SharedPreferences? prefs,
  }) {
    return ProviderScope(
      overrides: [
        if (prefs != null) sharedPreferencesProvider.overrideWithValue(prefs),
      ],
      child: MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: QuietMarkdownPreview(
            markdownData: markdownData,
            onMarkdownChanged: onMarkdownChanged,
            interactiveChecklists: interactiveChecklists,
            shrinkWrap: shrinkWrap,
          ),
        ),
      ),
    );
  }

  group('QuietMarkdownPreview Checklist Tests', () {
    testWidgets('shows plain multiline descriptions below completed titles', (tester) async {
      const metadata = TaskMetadata(
        id: '03fe77cf-8000-4d05-ba80-d365fd69b17c',
        description: 'Plain **details**\n- [ ] literal text',
      );
      await tester.pumpWidget(buildPreviewTestWidget(
        markdownData: '- [x] Finished${metadata.comment}\n- [ ] Next\n\nOutside a task${metadata.comment}',
      ));
      await tester.pumpAndSettle();
      final row = find.textContaining('Plain **details**\n- [ ] literal text', findRichText: true);
      expect(row, findsOneWidget);
      expect(find.byIcon(PhosphorIconsFill.checkCircle), findsOneWidget);
      expect(find.byIcon(PhosphorIconsRegular.circle), findsOneWidget);
      final span = tester.widget<RichText>(row).text as TextSpan;
      expect(span.toPlainText(), contains('Finished'));
      expect(span.toPlainText(), isNot(contains('qp-task')));
      expect(
        find.textContaining('Outside a task <!-- qp-task:v1', findRichText: true),
        findsOneWidget,
      );
      TextStyle? detailStyle;
      span.visitChildren((part) {
        if (part is TextSpan && part.text?.contains('Plain **details**') == true) {
          detailStyle = part.style;
        }
        return true;
      });
      expect(detailStyle?.decoration, TextDecoration.none);
    });

    testWidgets(
      'renders PhosphorIconsRegular.circle for unchecked and PhosphorIconsFill.checkCircle for checked',
      (tester) async {
        const md = '''
- [ ] Milk
- [x] Eggs
''';
        await tester.pumpWidget(buildPreviewTestWidget(markdownData: md));
        await tester.pumpAndSettle();

        expect(find.byIcon(PhosphorIconsRegular.circle), findsOneWidget);
        expect(find.byIcon(PhosphorIconsFill.checkCircle), findsOneWidget);
      },
    );

    for (final shrinkWrap in [false, true]) {
      testWidgets(
        'short checklist stays at the left of the preview column (shrinkWrap: $shrinkWrap)',
        (tester) async {
          await tester.pumpWidget(
            buildPreviewTestWidget(
              markdownData: '- [ ] Milk\n- [x] Eggs',
              shrinkWrap: shrinkWrap,
            ),
          );
          await tester.pumpAndSettle();
          final icon = tester.getRect(find.byIcon(PhosphorIconsRegular.circle));
          final body = tester.getRect(find.byType(QuietMarkdownPreview));
          // At this 800dp viewport the page column is centered, but its short list
          // must fill that column rather than centering a content-sized row.
          expect(icon.left - body.left, lessThan(100));
          expect(
            tester.getRect(find.byIcon(PhosphorIconsFill.checkCircle)).left,
            icon.left,
          );
        },
      );
    }

    testWidgets(
      'tapping unchecked checkbox triggers onMarkdownChanged with - [x]',
      (tester) async {
        const md = '- [ ] Buy bread';
        String? updated;

        await tester.pumpWidget(
          buildPreviewTestWidget(
            markdownData: md,
            onMarkdownChanged: (val) => updated = val,
          ),
        );
        await tester.pumpAndSettle();

        final squareFinder = find.byIcon(PhosphorIconsRegular.circle);
        expect(squareFinder, findsOneWidget);

        await tester.tap(squareFinder);
        await tester.pumpAndSettle();

        expect(updated, equals('- [x] Buy bread'));
      },
    );

    testWidgets(
      'tapping checked checkbox triggers onMarkdownChanged with - [ ]',
      (tester) async {
        const md = '- [x] Clean room';
        String? updated;

        await tester.pumpWidget(
          buildPreviewTestWidget(
            markdownData: md,
            onMarkdownChanged: (val) => updated = val,
          ),
        );
        await tester.pumpAndSettle();

        final checkedFinder = find.byIcon(PhosphorIconsFill.checkCircle);
        expect(checkedFinder, findsOneWidget);

        await tester.tap(checkedFinder);
        await tester.pumpAndSettle();

        expect(updated, equals('- [ ] Clean room'));
      },
    );

    testWidgets('renders completed item text with strikethrough style', (
      tester,
    ) async {
      const md = '''
- [ ] Active task
- [x] Completed task
''';
      await tester.pumpWidget(buildPreviewTestWidget(markdownData: md));
      await tester.pumpAndSettle();

      // Find RichText widgets rendered by MarkdownBody
      final richTexts = tester.widgetList<RichText>(find.byType(RichText));
      bool foundStrikethrough = false;

      for (final rt in richTexts) {
        rt.text.visitChildren((span) {
          if (span is TextSpan &&
              span.text?.contains('Completed task') == true) {
            if (span.style?.decoration == TextDecoration.lineThrough) {
              foundStrikethrough = true;
            }
          }
          return true;
        });
      }

      expect(foundStrikethrough, isTrue);
    });

    testWidgets(
      'does NOT trigger onMarkdownChanged when interactiveChecklists is false',
      (tester) async {
        const md = '- [ ] Buy tea';
        String? updated;

        await tester.pumpWidget(
          buildPreviewTestWidget(
            markdownData: md,
            interactiveChecklists: false,
            onMarkdownChanged: (val) => updated = val,
          ),
        );
        await tester.pumpAndSettle();

        final squareFinder = find.byIcon(PhosphorIconsRegular.circle);
        expect(squareFinder, findsOneWidget);

        await tester.tap(squareFinder);
        await tester.pumpAndSettle();

        expect(updated, isNull);
      },
    );

    testWidgets(
      'does NOT trigger onMarkdownChanged when onMarkdownChanged is null (read only)',
      (tester) async {
        const md = '- [ ] Read only item';

        await tester.pumpWidget(
          buildPreviewTestWidget(markdownData: md, onMarkdownChanged: null),
        );
        await tester.pumpAndSettle();

        final squareFinder = find.byIcon(PhosphorIconsRegular.circle);
        expect(squareFinder, findsOneWidget);

        // Tapping should not cause errors
        await tester.tap(squareFinder);
        await tester.pumpAndSettle();
      },
    );

    testWidgets('works in shrinkWrap: true mode', (tester) async {
      const md = '''
- [ ] Shrink task 1
- [x] Shrink task 2
''';
      String? updated;

      await tester.pumpWidget(
        buildPreviewTestWidget(
          markdownData: md,
          shrinkWrap: true,
          onMarkdownChanged: (val) => updated = val,
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byIcon(PhosphorIconsRegular.circle), findsOneWidget);
      expect(find.byIcon(PhosphorIconsFill.checkCircle), findsOneWidget);

      await tester.tap(find.byIcon(PhosphorIconsRegular.circle));
      await tester.pumpAndSettle();

      expect(
        updated,
        equals('''
- [x] Shrink task 1
- [x] Shrink task 2
'''),
      );
    });

    testWidgets('toggles multiple checklist items individually in order', (
      tester,
    ) async {
      const md = '''
- [ ] Task A
- [ ] Task B
- [ ] Task C
''';
      String currentMd = md;

      Widget buildWidget() {
        return ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  return QuietMarkdownPreview(
                    markdownData: currentMd,
                    onMarkdownChanged: (val) {
                      setState(() {
                        currentMd = val;
                      });
                    },
                  );
                },
              ),
            ),
          ),
        );
      }

      await tester.pumpWidget(buildWidget());
      await tester.pumpAndSettle();

      expect(find.byIcon(PhosphorIconsRegular.circle), findsNWidgets(3));
      expect(find.byIcon(PhosphorIconsFill.checkCircle), findsNothing);

      // Tap second item (Task B)
      await tester.tap(find.byIcon(PhosphorIconsRegular.circle).at(1));
      await tester.pumpAndSettle();

      expect(find.byIcon(PhosphorIconsRegular.circle), findsNWidgets(2));
      expect(find.byIcon(PhosphorIconsFill.checkCircle), findsOneWidget);
      expect(
        currentMd,
        equals('''
- [ ] Task A
- [x] Task B
- [ ] Task C
'''),
      );

      // Tap first item (Task A)
      await tester.tap(find.byIcon(PhosphorIconsRegular.circle).at(0));
      await tester.pumpAndSettle();

      expect(find.byIcon(PhosphorIconsRegular.circle), findsOneWidget);
      expect(find.byIcon(PhosphorIconsFill.checkCircle), findsNWidgets(2));
      expect(
        currentMd,
        equals('''
- [x] Task A
- [x] Task B
- [ ] Task C
'''),
      );

      // Uncheck Task B (now checked)
      await tester.tap(find.byIcon(PhosphorIconsFill.checkCircle).at(1));
      await tester.pumpAndSettle();

      expect(find.byIcon(PhosphorIconsRegular.circle), findsNWidgets(2));
      expect(find.byIcon(PhosphorIconsFill.checkCircle), findsOneWidget);
      expect(
        currentMd,
        equals('''
- [x] Task A
- [ ] Task B
- [ ] Task C
'''),
      );
    });
  });
}
