import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
// Syncfusion exposes these document types through its viewer callbacks.
// ignore: depend_on_referenced_packages
import 'package:syncfusion_flutter_pdf/pdf.dart' as sf;
import 'package:syncfusion_flutter_pdfviewer/pdfviewer.dart';
import 'package:syncfusion_pdfviewer_platform_interface/pdfviewer_platform_interface.dart';
import '../pdf/syncfusion_pdf_page_renderer_test.dart'
    show FakePdfViewerPlatform;
import 'document_viewer_save_test.dart' show SaveService, openSaveViewer;

void main() {
  setUp(() {
    final previous = PdfViewerPlatform.instance;
    PdfViewerPlatform.instance = FakePdfViewerPlatform()
      ..pageCountToReturn = 1
      ..heightsToReturn = [842]
      ..widthsToReturn = [595];
    addTearDown(() => PdfViewerPlatform.instance = previous);
  });

  testWidgets(
    'a password-protected PDF supports cancel, incorrect password, and retry',
    (tester) async {
      tester.view.physicalSize = const Size(390, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const password = 'open the test PDF';
      final document = sf.PdfDocument();
      document.pages.add();
      document.security.userPassword = password;
      final bytes = Uint8List.fromList(document.saveSync());
      document.dispose();

      await openSaveViewer(tester, SaveService(), pdfBytes: bytes);
      final passwordField = find.byType(TextFormField);
      expect(passwordField, findsOneWidget);
      expect(find.text('Document Unavailable'), findsNothing);

      await tester.tap(find.text('CANCEL', findRichText: true));
      await tester.pumpAndSettle();
      expect(passwordField, findsNothing);
      await tester.tap(find.text('Enter PDF password'));
      await tester.pumpAndSettle();
      expect(passwordField, findsOneWidget);

      await tester.enterText(passwordField, 'incorrect');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.text('Invalid Password'), findsOneWidget);
      expect(find.byType(SfPdfViewer), findsOneWidget);

      await tester.enterText(passwordField, password);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      for (
        var attempt = 0;
        attempt < 20 && find.text('Enter PDF password').evaluate().isNotEmpty;
        attempt++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(passwordField, findsNothing);
      expect(find.text('Enter PDF password'), findsNothing);
      expect(find.textContaining('Page 1 of 1'), findsOneWidget);
      final viewer = tester.widget<SfPdfViewer>(find.byType(SfPdfViewer));
      expect(viewer.controller!.pageCount, 1);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 600));
    },
  );
  testWidgets(
    'PDF load failure shows error and Try Again reloads the document',
    (tester) async {
      final service = SaveService();
      await openSaveViewer(tester, service);
      final viewer = tester.widget<SfPdfViewer>(find.byType(SfPdfViewer));
      viewer.onDocumentLoadFailed!(
        PdfDocumentLoadFailedDetails(
          'Format Error',
          'This document cannot be opened because it is corrupted or not a PDF.',
        ),
      );
      await tester.pump();
      expect(find.text('Document Unavailable'), findsOneWidget);
      expect(find.textContaining('corrupted or not a PDF'), findsOneWidget);
      expect(find.byType(SfPdfViewer), findsNothing);
      expect(find.byTooltip('Zoom in'), findsNothing);
      expect(find.textContaining('Page 1 of'), findsNothing);
      await tester.tap(find.text('Try Again'));
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(milliseconds: 600));
      expect(service.resolveCalls, 1);
      expect(find.text('Document Unavailable'), findsNothing);
      expect(find.byType(SfPdfViewer), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 600));
    },
  );
  testWidgets('Go to page validates against the loaded PDF page total', (
    tester,
  ) async {
    final platform = PdfViewerPlatform.instance as FakePdfViewerPlatform;
    platform.pageCountToReturn = 4;
    platform.heightsToReturn = List.filled(4, 842);
    platform.widthsToReturn = List.filled(4, 595);
    final service = SaveService();
    await openSaveViewer(tester, service, actualPages: 4);
    expect(
      service.resolution.data!.pageCount,
      1,
    ); // deliberately stale metadata
    final viewer = tester.widget<SfPdfViewer>(find.byType(SfPdfViewer));
    for (
      var attempt = 0;
      attempt < 40 && find.byTooltip('Go to page').evaluate().isEmpty;
      attempt++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(viewer.controller!.pageCount, 4);
    expect(find.byTooltip('Go to page'), findsOneWidget);
    await tester.tap(find.byTooltip('Document options'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Go to page'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    final pageField = find.byType(TextFormField);
    expect(pageField, findsOneWidget);
    for (final invalidPage in ['0', '5', '1.5']) {
      await tester.enterText(pageField, invalidPage);
      await tester.tap(find.text('Go'));
      await tester.pump();
      expect(find.text('Enter a page from 1 to 4.'), findsOneWidget);
      expect(viewer.controller!.pageNumber, 1);
    }
    await tester.enterText(pageField, '4');
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(viewer.controller!.pageNumber, 4);
    expect(find.textContaining('Page 4 of 4 (4 pages)'), findsOneWidget);
    expect(find.textContaining('Page 4 of 1'), findsNothing);
    await tester.tap(find.textContaining('Page 4 of 4 (4 pages)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(pageField, findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(viewer.controller!.pageNumber, 4);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(milliseconds: 600));
  });
}
