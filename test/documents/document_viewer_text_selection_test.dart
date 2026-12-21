import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pdf/pdf.dart' as pw;
import 'package:pdf/widgets.dart' as pw_widgets;
import 'package:quitepaper/app/theme/app_theme.dart';
import 'package:quitepaper/core/documents/document_provider.dart';
import 'package:quitepaper/core/documents/presentation/document_viewer_screen.dart';
import 'package:quitepaper/core/uri/quiet_paper_uri.dart';
import 'package:quitepaper/core/uri/resource_resolver.dart';
import 'package:syncfusion_flutter_pdfviewer/pdfviewer.dart';
import 'package:syncfusion_pdfviewer_platform_interface/pdfviewer_platform_interface.dart';
import '../pdf/syncfusion_pdf_page_renderer_test.dart'
    show FakePdfViewerPlatform;
import 'document_viewer_save_test.dart' show SaveService;

Future<Uint8List> _generateTestPdf() async {
  final pdf = pw_widgets.Document();
  pdf.addPage(
    pw_widgets.Page(
      pageFormat: pw.PdfPageFormat.a4,
      build: (pw_widgets.Context context) {
        return pw_widgets.Center(
          child: pw_widgets.Text(
            'Selection phase admit certificate candidate roll number 42615302658',
            style: const pw_widgets.TextStyle(fontSize: 16),
          ),
        );
      },
    ),
  );
  return pdf.save();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('DocumentViewerScreen Custom Text Selection & Search Tests', () {
    late Uint8List samplePdfBytes;
    const testDocId = 'doc-selection-test';

    setUp(() async {
      final previous = PdfViewerPlatform.instance;
      PdfViewerPlatform.instance = FakePdfViewerPlatform()
        ..pageCountToReturn = 1
        ..heightsToReturn = [842]
        ..widthsToReturn = [595];
      addTearDown(() => PdfViewerPlatform.instance = previous);
      samplePdfBytes = await _generateTestPdf();
    });

    testWidgets(
      'PDF selection keeps text readable and exposes overflow actions',
      (tester) async {
        tester.view.physicalSize = const Size(360, 780);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final resolution = ResourceResolution.available(
          QuietPaperUri.document(testDocId),
          ResolvedDocumentInfo(
            documentId: testDocId,
            title: 'Admit Card',
            pdfBytes: samplePdfBytes,
            pageCount: 1,
            byteSize: samplePdfBytes.length,
            sha256: 'mocksha',
            ocrState: 'ready',
          ),
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              documentServiceProvider.overrideWithValue(SaveService()),
            ],
            child: MaterialApp(
              theme: AppTheme.light().copyWith(
                platform: TargetPlatform.android,
              ),
              home: DocumentViewerScreen(
                documentId: testDocId,
                title: 'Admit Card',
                initialResolution: resolution,
              ),
            ),
          ),
        );

        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        await tester.pump(const Duration(milliseconds: 600));

        expect(find.text('Admit Card'), findsWidgets);

        // Open overflow menu
        await tester.tap(find.byIcon(Icons.more_vert_rounded));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));

        expect(find.text('Search in Document'), findsOneWidget);
        await tester.tapAt(const Offset(14, 400));
        await tester.pump(const Duration(milliseconds: 300));

        final viewerFinder = find.byType(SfPdfViewer);
        final viewer = tester.widget<SfPdfViewer>(viewerFinder);
        final selectionTheme = TextSelectionTheme.of(
          tester.element(viewerFinder),
        );
        expect(selectionTheme.selectionColor!.a, inExclusiveRange(0.0, 0.5));

        viewer.onTextSelectionChanged!(
          PdfTextSelectionChangedDetails(
            'Selection phase',
            const Rect.fromLTWH(45, 260, 150, 20),
          ),
        );
        await tester.pump();
        expect(find.text('Copy').hitTestable(), findsOneWidget);
        expect(find.text('Search').hitTestable(), findsNothing);

        final toolbar = find.byType(TextSelectionToolbar);
        await tester.tap(
          find.descendant(of: toolbar, matching: find.byIcon(Icons.more_vert)),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(
          find.descendant(of: toolbar, matching: find.byIcon(Icons.arrow_back)),
          findsOneWidget,
        );
        expect(find.text('Search').hitTestable(), findsOneWidget);

        viewer.onTextSelectionChanged!(
          PdfTextSelectionChangedDetails(null, null),
        );
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(milliseconds: 600));
      },
    );
  });
}
