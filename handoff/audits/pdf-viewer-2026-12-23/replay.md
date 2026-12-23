# PDF viewer audit replay

Run from the repository root on a Linux desktop with Flutter, the normal
Linux build dependencies, Python and Pillow. Use synthetic input and an
isolated working directory. The fenced sources below can be extracted
directly into temporary files. The profile build uses the usual Linux
profile bundle path.

```bash
audit=$(mktemp -d /tmp/qp-pdf-audit.XXXXXX)
replay=handoff/audits/pdf-viewer-2026-12-23/replay.md
python - "$replay" "$audit" <<'PY'
from pathlib import Path
import re
import sys

source = Path(sys.argv[1]).read_text()
audit = Path(sys.argv[2])
fixture = re.findall(r"^```python\n(.*?)^```", source, re.M | re.S)
dart = re.findall(r"^```dart\n(.*?)^```", source, re.M | re.S)
(audit / "fixture.py").write_text(fixture[0])
(audit / "native.dart").write_text(dart[0])
(audit / "probes.dart").write_text(dart[1])
PY
python "$audit/fixture.py"
flutter build linux --profile --no-pub --target "$audit/native.dart"

run_pdf_audit() {
  local pass="$1"
  local state="$audit/$pass"
  mkdir -p "$state"/{tmp,live,config/quitepaper,data,cache}
  printf '%s\n' '{"width":1180,"height":680,"is_maximized":false}' \
    > "$state/config/quitepaper/window_state.json"
  QP_PDF_AUDIT_PASS="$pass" QP_PDF_AUDIT_ROOT="$state/live" \
    QP_PDF_AUDIT_FIXTURE="$audit/scan.pdf" \
    TMPDIR="$state/tmp" XDG_CONFIG_HOME="$state/config" \
    XDG_DATA_HOME="$state/data" XDG_CACHE_HOME="$state/cache" \
    /usr/bin/time -v timeout 150s build/linux/x64/profile/bundle/quitepaper \
    > "$state/measurements.jsonl" 2> "$state/runtime.log"
}

run_pdf_audit navigation
run_pdf_audit followup
run_pdf_audit annotations
```

The navigation pass runs the same open and jump sequence as the baseline.
It exits after the last navigation batch. The follow-up starts in a fresh
process and includes search, scan navigation, zoom, malformed input,
and thumbnail cache tiers. The annotations pass waits for a replacement
viewer instance after reload, exercises normal Back, then adds 100
annotations and saves and reopens the resulting PDF. Reused state
directories can warm cache reads. Use a fresh directory for each benchmark pair.

## Scan fixture

<details>
<summary>Python fixture source</summary>

```python
from random import Random
from PIL import Image, ImageDraw, ImageFont, ImageOps
from pathlib import Path

rng = Random(7322)
font = ImageFont.load_default(size=28)
pages = []
for number in range(1, 41):
    # Noise and uneven illumination simulate paper. Text is baked into the raster.
    background = Image.frombytes('L', (180, 240),
        bytes(rng.randrange(238, 256) for _ in range(180 * 240)))
    page = background.resize((1440, 1920), Image.Resampling.BILINEAR)
    draw = ImageDraw.Draw(page)
    draw.text((110, 100), f'Audit scan page {number}', fill=18, font=font)
    for row in range(33):
        draw.text((110 + rng.randrange(8), 210 + row * 46),
            f'{number:02}-{row:02}  Synthetic image-only scanned paper, line item {rng.randrange(10000)}',
            fill=rng.randrange(8, 60), font=font)
    pages.append(ImageOps.colorize(page, '#252226', '#fff9ed'))
pages[0].save(Path(__file__).with_name('scan.pdf'), save_all=True,
              append_images=pages[1:], resolution=180, quality=55)
```

</details>

## Native profile harness

<details>
<summary>Dart harness source</summary>

```dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:syncfusion_flutter_pdfviewer/pdfviewer.dart';
import 'package:syncfusion_flutter_pdfviewer/src/control/pdf_page_view.dart';
import 'package:quitepaper/app/theme/app_theme.dart';
import 'package:quitepaper/core/crypto/key_manager.dart';
import 'package:quitepaper/core/database/app_database.dart';
import 'package:quitepaper/core/documents/document_models.dart';
import 'package:quitepaper/core/documents/document_provider.dart';
import 'package:quitepaper/core/documents/document_service.dart';
import 'package:quitepaper/core/documents/document_storage.dart';
import 'package:quitepaper/core/documents/pdf_thumbnail_service.dart';
import 'package:quitepaper/core/documents/presentation/document_viewer_screen.dart';
import 'package:quitepaper/core/documents/presentation/widgets/pdf_thumbnail_sidebar.dart';

final nav = GlobalKey<NavigatorState>();
final frames = <ui.FrameTiming>[];
final errors = <String>[];
final stopwatch = Stopwatch()..start();
final ids = <String, String>{};
final totals = {'small': 4, 'long': 500, 'scan': 40, 'corrupt': 1};
late final DocumentService service;
late final PdfThumbnailService thumbs;
late final Directory root;
late final AppDatabase database;

class TestKeys implements KeyManager {
  final bytes = Uint8List.fromList(List.generate(32, (index) => index + 1));
  @override
  bool get isUnlocked => true;
  @override
  Uint8List getMasterKey() => bytes;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void report(String phase, Map<String, Object?> values) {
  stdout.writeln(jsonEncode({'phase': phase, ...values}));
}

Future<void> pause([int milliseconds = 100]) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

Future<void> waitFor(bool Function() condition, String label) async {
  final start = stopwatch.elapsedMilliseconds;
  while (!condition()) {
    if (stopwatch.elapsedMilliseconds - start > 15000) {
      throw StateError('Timed out waiting for $label');
    }
    await pause(12);
  }
}

Iterable<T> items<T extends Widget>([Element? root]) sync* {
  final matches = <T>[];
  void visit(Element element) {
    if (element.widget is T) matches.add(element.widget as T);
    element.visitChildren(visit);
  }

  if (root != null)
    visit(root);
  else
    WidgetsBinding.instance.rootElement!.visitChildren(visit);
  yield* matches;
}

PdfViewerController? get controller => items<SfPdfViewer>().firstOrNull?.controller;
bool pageHasRaster(int page) {
  var found = false;
  void visit(Element element) {
    final candidate = element.widget;
    if (candidate is PdfPageView && candidate.pageIndex == page - 1) {
      found = items<RawImage>(element).any((image) => image.image != null);
    } else if (!found) {
      element.visitChildren(visit);
    }
  }

  WidgetsBinding.instance.rootElement!.visitChildren(visit);
  return found;
}

int now() => stopwatch.elapsedMilliseconds;
int rss() => ProcessInfo.currentRss ~/ (1024 * 1024);
bool label(String text) => items<Text>().any((item) => item.data == text);

Future<Uint8List> makeVector(int count) async {
  final pdf = pw.Document();
  for (var page = 1; page <= count; page++) {
    pdf.addPage(
      pw.Page(
        pageFormat: page % 20 == 0 ? PdfPageFormat.a4.landscape : PdfPageFormat.a4,
        build: (_) => pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Text('Document audit page $page', style: const pw.TextStyle(fontSize: 26)),
            pw.Text('Needle unique match $page', style: const pw.TextStyle(fontSize: 18)),
            for (var line = 0; line < 25; line++)
              pw.Text('Audit page $page, line $line. The quick brown fox reads this page.'),
          ],
        ),
      ),
    );
  }
  return pdf.save();
}

Future<void> open(String fixture, bool sidebar, int run) async {
  await (await SharedPreferences.getInstance()).setBool('setting_pdf_thumbnail_sidebar_open', sidebar);
  final before = now();
  final beforeRss = rss();
  final route = MaterialPageRoute<void>(
    builder: (_) => DocumentViewerScreen(documentId: ids[fixture]!, title: 'Audit $fixture'),
  );
  unawaited(nav.currentState!.push(route));
  if (fixture == 'corrupt') {
    await waitFor(() => label('Document Unavailable'), 'error UI');
    report('corrupt', {'ms': now() - before, 'retry': label('Try Again')});
    return;
  }
  await waitFor(
    () =>
        controller?.pageCount == totals[fixture] &&
        items<Tooltip>().any((item) => item.message == 'Go to page'),
    'loaded page action',
  );
  final loaded = now() - before;
  await waitFor(() => pageHasRaster(1), 'first raster');
  report('open', {
    'fixture': fixture,
    'sidebar': sidebar,
    'run': run,
    'loadedMs': loaded,
    'rasterMs': now() - before,
    'rssBeforeMiB': beforeRss,
    'rssRasterMiB': rss(),
    'viewPx': [
      View.of(nav.currentContext!).physicalSize.width,
      View.of(nav.currentContext!).physicalSize.height,
    ],
    'dpr': View.of(nav.currentContext!).devicePixelRatio,
    'sidebarVisible': items<PdfThumbnailSidebar>().isNotEmpty,
  });
  await pause(400);
}

Future<void> close() async {
  await nav.currentState!.maybePop();
  await pause(500);
}

int percentile(List<int> values, double p) {
  final sorted = List<int>.of(values)..sort();
  return sorted[(p * sorted.length).ceil() - 1];
}

void frameReport(String phase, Map<String, Object?> fields) {
  final build = frames.map((frame) => frame.buildDuration.inMicroseconds).toList();
  final raster = frames.map((frame) => frame.rasterDuration.inMicroseconds).toList();
  report(phase, {
    ...fields,
    'frames': frames.length,
    'buildP95Us': build.isEmpty ? null : percentile(build, .95),
    'rasterP95Us': raster.isEmpty ? null : percentile(raster, .95),
    'over16_7': [
      for (final frame in frames)
        if (frame.buildDuration.inMicroseconds > 16700 || frame.rasterDuration.inMicroseconds > 16700)
          frame,
    ].length,
    'rssMiB': rss(),
  });
}

Future<void> jumps(String fixture, bool sidebar, List<int> pages) async {
  frames.clear();
  final stateTimes = <int>[];
  final rasterTimes = <int>[];
  for (final page in pages) {
    final before = now();
    controller!.jumpToPage(page);
    await waitFor(() => controller!.pageNumber == page, 'page state $page');
    stateTimes.add(now() - before);
    await waitFor(() => pageHasRaster(page), 'page raster $page');
    rasterTimes.add(now() - before);
    await pause(140);
  }
  await pause(1100);
  frameReport('jumps', {
    'fixture': fixture,
    'sidebar': sidebar,
    'pages': pages,
    'stateMs': stateTimes,
    'rasterMs': rasterTimes,
  });
}

Future<void> search(String fixture, String query, int expected) async {
  final before = now();
  final result = controller!.searchText(query);
  int? first;
  void track() {
    if (result.totalInstanceCount > 0) first ??= now() - before;
  }

  result.addListener(track);
  track();
  var deadlineReached = false;
  while (!result.isSearchCompleted && (expected == 0 || result.totalInstanceCount < expected)) {
    if (now() - before >= 15000) {
      deadlineReached = true;
      break;
    }
    await pause(12);
  }
  report('search', {
    'fixture': fixture,
    'query': query,
    'firstMs': first,
    'elapsedMs': now() - before,
    'matches': result.totalInstanceCount,
    'expected': expected,
    'completionFlag': result.isSearchCompleted,
    'deadlineReached': deadlineReached,
  });
  result.removeListener(track);
  result.clear();
  await pause(300);
}

Future<void> zoom() async {
  frames.clear();
  final before = now();
  final targets = [
    for (var i = 0; i < 8; i++) ...[2.0, 5.0, 1.0],
  ];
  for (final target in targets) {
    controller!.zoomLevel = target;
    await waitFor(() => controller!.zoomLevel == target, 'zoom $target');
    await pause(75);
  }
  await pause(1100);
  frameReport('zoom', {
    'steps': targets.length,
    'elapsedWithPacingMs': now() - before,
    'final': controller!.zoomLevel,
  });
}

Future<void> thumbnailLayers() async {
  final info = (await service.resolveDocument(ids['scan']!)).data!;
  final doc = info.documentId;
  await thumbs.deleteThumbnails(doc);
  final indices = [for (var i = 0; i < 40; i++) i];
  for (final tier in ['cold', 'disk', 'memory']) {
    if (tier == 'disk') thumbs.invalidateMemoryCache(doc);
    final before = now();
    final results = <Uint8List>[];
    for (var offset = 0; offset < indices.length; offset += 4) {
      final batch = await Future.wait(
        indices
            .skip(offset)
            .take(4)
            .map(
              (index) =>
                  thumbs.getPageThumbnail(documentId: doc, pageIndex: index, pdfBytes: info.pdfBytes),
            ),
      );
      results.addAll(batch.whereType<Uint8List>());
    }
    final received = now() - before;
    await thumbs.flushPendingWrites();
    report('thumbs', {
      'tier': tier,
      'receivedMs': received,
      'allWritesMs': now() - before,
      'received': results.length,
      'pngBytes': results.fold<int>(0, (sum, png) => sum + png.length),
      'rssMiB': rss(),
    });
  }
}

Future<void> annotationReplay() async {
  await open('small', false, 0);
  final originalKey = items<SfPdfViewer>().first.key;
  final original = controller!;
  original.addAnnotation(
    StickyNoteAnnotation(
      pageNumber: 1,
      position: const Offset(40, 50),
      icon: PdfStickyNoteIcon.note,
      text: 'Native unsaved note',
    ),
  );
  await pause(100);
  final before = original.getAnnotations().length;
  items<PopupMenuButton<String>>().first.onSelected!('reload');
  await waitFor(
    () =>
        label('Document Unavailable') ||
        (items<SfPdfViewer>().firstOrNull?.key != originalKey &&
            items<Tooltip>().any((item) => item.message == 'Go to page') &&
            pageHasRaster(1)),
    'new viewer or load error',
  );
  final after = original.getAnnotations().length;
  final unavailable = label('Document Unavailable');
  await nav.currentState!.maybePop();
  await pause(1600);
  final normalBackClosed = !nav.currentState!.canPop();
  final persisted = await service.hasAnnotatedDocument(ids['small']!);
  report('nativeReload', {
    'before': before,
    'after': after,
    'unavailable': unavailable,
    'normalBackClosed': normalBackClosed,
    'persisted': persisted,
  });
  if (!normalBackClosed) {
    nav.currentState!.pop();
    await pause(500);
  }
  await open('small', false, 0);
  report('nativeReloadReopen', {'annotations': controller!.getAnnotations().length});
  await close();

  await service.revertToOriginalDocument(ids['small']!);
  await open('small', false, 0);
  final addStart = now();
  for (var index = 0; index < 100; index++) {
    controller!.addAnnotation(
      StickyNoteAnnotation(
        pageNumber: 1 + index % 4,
        position: Offset(45 + index % 9 * 35.0, 60 + index % 11 * 38.0),
        icon: PdfStickyNoteIcon.note,
        text: 'Audit annotation $index',
      ),
    );
  }
  final inserted = controller!.getAnnotations().length;
  final addMs = now() - addStart;
  await pause(200);
  final save = items<IconButton>().firstWhere((item) => item.tooltip == 'Save Annotations');
  final saveStart = now();
  save.onPressed!();
  await waitFor(
    () => !items<IconButton>().any((item) => item.tooltip == 'Save Annotations'),
    'annotations saved',
  );
  final saveMs = now() - saveStart;
  final savedBytes = (await service.resolveAnnotatedBytes(ids['small']!))!.length;
  await close();
  await open('small', false, 0);
  report('nativeAnnotationStress', {
    'added': inserted,
    'addMs': addMs,
    'saveMs': saveMs,
    'savedBytes': savedBytes,
    'reopened': controller!.getAnnotations().length,
  });
  await close();
}

Future<void> run() async {
  await waitFor(() => nav.currentState != null, 'application startup');
  await pause(700);
  report('start', {'rssMiB': rss()});
  if (Platform.environment['QP_PDF_AUDIT_PASS'] == 'annotations') {
    await annotationReplay();
    report('end', {'errors': errors, 'rssMiB': rss(), 'peakMiB': ProcessInfo.maxRss ~/ (1024 * 1024)});
    return;
  }

  if (Platform.environment['QP_PDF_AUDIT_PASS'] == 'navigation') {
    for (var run = 1; run <= 3; run++) {
      for (final fixture in ['small', 'long', 'scan']) {
        await open(fixture, false, run);
        await close();
      }
    }
    final longPages = [250, 499, 19, 400, 2, 333, 75, 500, 148, 21, 287, 61, 211, 88, 456, 1];
    for (final sidebar in [false, true, true]) {
      await open('long', sidebar, 0);
      await jumps('long', sidebar, longPages);
      await close();
    }
    report('end', {'errors': errors, 'rssMiB': rss(), 'peakMiB': ProcessInfo.maxRss ~/ (1024 * 1024)});
    return;
  }
  await open('long', false, 0);
  await search('long', 'needle', 500);
  await search('long', 'absenttermxyz', 0);
  await close();
  await open('scan', false, 0);
  await jumps('scan', false, [22, 39, 7, 31, 3, 40, 1, 14, 38, 2]);
  await zoom();
  await search('scan', 'synthetic', 0);
  await close();
  await open('corrupt', false, 0);
  await close();
  await thumbnailLayers();
  await open('small', false, 0);
  final original = controller!;
  original.addAnnotation(
    StickyNoteAnnotation(
      pageNumber: 1,
      position: const Offset(40, 50),
      icon: PdfStickyNoteIcon.note,
      text: 'Native unsaved note',
    ),
  );
  await pause(100);
  final annotationsBefore = original.getAnnotations().length;
  items<PopupMenuButton<String>>().first.onSelected!('reload');
  await waitFor(
    () =>
        label('Document Unavailable') ||
        (items<Tooltip>().any((item) => item.message == 'Go to page') && pageHasRaster(1)),
    'reload outcome',
  );
  report('dirtyReload', {
    'before': annotationsBefore,
    'after': original.getAnnotations().length,
    'unavailable': label('Document Unavailable'),
    'dirtyAction': items<Tooltip>().any((item) => item.message == 'Save Annotations'),
    'persisted': await service.hasAnnotatedDocument(ids['small']!),
  });
  nav.currentState!.pop();
  await pause(500);
  await open('small', false, 0);
  report('dirtyReloadReopen', {'annotations': controller!.getAnnotations().length});
  await close();
  await pause(1000);
  report('end', {'errors': errors, 'rssMiB': rss(), 'peakMiB': ProcessInfo.maxRss ~/ (1024 * 1024)});
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});
  root = Directory(Platform.environment['QP_PDF_AUDIT_ROOT']!);
  database = AppDatabase.memory();
  final key = TestKeys();
  thumbs = PdfThumbnailService(keyManager: key, customDirectory: root);
  service = DocumentService(
    database: database,
    keyManager: key,
    thumbnailService: thumbs,
    storage: DocumentLocalStorage(
      customDocumentsDirectory: Directory('${root.path}/documents'),
      customTempDirectory: Directory('${root.path}/temp'),
    ),
  );
  for (final fixture in totals.keys) {
    final bytes = switch (fixture) {
      'scan' => await File(Platform.environment['QP_PDF_AUDIT_FIXTURE'] ?? '${root.parent.path}/scan.pdf').readAsBytes(),
      'corrupt' => Uint8List.fromList(utf8.encode('%PDF-1.7\ninvalid audit data')),
      _ => await makeVector(totals[fixture]!),
    };
    final added = await service.createDocumentFromPdfBytes(
      pdfBytes: bytes,
      pageCount: totals[fixture]!,
      title: 'Audit $fixture',
      source: DocumentSource.importedPdf,
      autoRunOcr: false,
    );
    ids[fixture] = added.document.id;
    report('fixture', {'fixture': fixture, 'bytes': bytes.length, 'pages': totals[fixture]});
  }
  FlutterError.onError = (details) {
    errors.add(details.exceptionAsString());
    FlutterError.presentError(details);
  };
  ui.PlatformDispatcher.instance.onError = (error, stack) {
    errors.add(error.toString());
    stderr.writeln('$error\n$stack');
    return true;
  };
  WidgetsBinding.instance.addTimingsCallback(frames.addAll);
  runApp(
    ProviderScope(
      overrides: [
        documentServiceProvider.overrideWithValue(service),
        pdfThumbnailServiceProvider.overrideWithValue(thumbs),
      ],
      child: MaterialApp(
        navigatorKey: nav,
        title: 'PDF Viewer Audit',
        theme: AppTheme.light(),
        home: const Scaffold(body: Center(child: Text('Synthetic PDF audit'))),
      ),
    ),
  );
  try {
    await run();
    await database.close();
    exit(0);
  } catch (error, stack) {
    report('failure', {'error': error.toString(), 'errors': errors, 'stack': stack.toString()});
    await database.close();
    exit(1);
  }
}
```

</details>

## Widget probes

With the `audit` variable from the extraction step, copy the probe beside
the existing document tests so its relative imports resolve. The temporary
file can be removed after the run.

```bash
probe=test/documents/_local_pdf_audit_test.dart
test ! -e "$probe" &&
  cp "$audit/probes.dart" "$probe" &&
  (trap 'rm -f "$probe"' EXIT
   flutter test --no-pub --reporter expanded "$probe")
```

<details>
<summary>Dart widget probe source</summary>

```dart
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:quitepaper/app/theme/app_theme.dart';
import 'package:quitepaper/core/documents/document_provider.dart';
import 'package:quitepaper/core/documents/presentation/document_viewer_screen.dart';
import 'package:quitepaper/core/documents/presentation/quiet_document_card.dart';
import 'package:quitepaper/core/uri/quiet_paper_uri.dart';
import 'package:quitepaper/core/uri/resource_resolver.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart' as sf;
import 'package:syncfusion_flutter_pdfviewer/pdfviewer.dart';
import 'package:syncfusion_pdfviewer_platform_interface/pdfviewer_platform_interface.dart';

import '../pdf/syncfusion_pdf_page_renderer_test.dart' show FakePdfViewerPlatform;
import 'document_viewer_save_test.dart' show SaveService, SaveThumbnails, openSaveViewer;

class RevertRaceService extends SaveService {
  Uint8List? derivative;
  int revertCalls = 0;

  @override
  Future<Uint8List?> resolveAnnotatedBytes(String documentId) async => derivative;

  @override
  Future<void> saveAnnotatedDocument({
    required String documentId,
    required Uint8List annotatedPdfBytes,
  }) async {
    await super.saveAnnotatedDocument(documentId: documentId, annotatedPdfBytes: annotatedPdfBytes);
    derivative = annotatedPdfBytes;
  }

  @override
  Future<void> revertToOriginalDocument(String documentId) async {
    revertCalls++;
    derivative = null;
  }
}

SfPdfViewer viewer(WidgetTester tester) => tester.widget(find.byType(SfPdfViewer));

Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 4; ++i) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
    await tester.pump(const Duration(milliseconds: 600));
  }
}

Future<void> dispose(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(milliseconds: 600));
}

Future<void> choose(WidgetTester tester, String title) async {
  await tester.tap(find.byTooltip('Document options'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  final item = find.text(title).last;
  await tester.ensureVisible(item);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  await tester.tap(item);
  await tester.pump();
}

void main() {
  late FakePdfViewerPlatform platform;
  setUp(() {
    final old = PdfViewerPlatform.instance;
    platform = FakePdfViewerPlatform()
      ..pageCountToReturn = 1
      ..widthsToReturn = [595]
      ..heightsToReturn = [842];
    PdfViewerPlatform.instance = platform;
    addTearDown(() => PdfViewerPlatform.instance = old);
  });

  testWidgets('reload with one unsaved annotation and inspect Back snapshot', (tester) async {
    final service = SaveService();
    await openSaveViewer(tester, service);
    final original = viewer(tester);
    original.controller!.addAnnotation(
      StickyNoteAnnotation(
        text: 'Unsaved',
        pageNumber: 1,
        position: const Offset(30, 40),
        icon: PdfStickyNoteIcon.note,
      ),
    );
    await tester.pump();
    expect(original.controller!.getAnnotations(), hasLength(1));
    final menu = tester.widget<PopupMenuButton<String>>(find.byType(PopupMenuButton<String>));
    menu.onSelected!('reload');
    await tester.pump();
    await settle(tester);
    print(
      'AUDIT reload stage labels=${tester.widgetList<Text>(find.byType(Text)).map((t) => t.data).take(16).toList()} resolves=${service.resolveCalls} saved=${service.saved.length}',
    );
    expect(find.text('Document Unavailable'), findsOneWidget);
    expect(original.controller!.getAnnotations(), isEmpty);
    expect(find.byTooltip('Save Annotations'), findsOneWidget);
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.pop();
    await settle(tester);
    expect(service.saved, isEmpty);
    await tester.tap(find.text('Open'));
    await settle(tester);
    expect(viewer(tester).controller!.getAnnotations(), isEmpty);
    print('AUDIT dirty reload error, controller annotations=0, no save, reopen annotations=0');
    await dispose(tester);
  });

  testWidgets('card opens missing or locked prefetched content', (tester) async {
    for (final locked in [false, true]) {
      final service = SaveService();
      final uri = QuietPaperUri.document('missing-doc');
      service.resolution = locked
          ? ResourceResolution.locked(uri)
          : ResourceResolution.missing(uri);
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            documentServiceProvider.overrideWithValue(service),
            pdfThumbnailServiceProvider.overrideWithValue(SaveThumbnails()),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Scaffold(
              body: QuietDocumentCard(
                documentId: 'missing-doc',
                title: 'Unavailable test',
                uriString: uri.toUriString(),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await settle(tester);
      await tester.tap(find.text('Unavailable test'));
      await settle(tester);
      final spinner = find.text('Decrypting document...').evaluate().length;
      print(
        'AUDIT initialResolution locked=$locked spinner=$spinner resolves=${service.resolveCalls} retry=${find.text('Try Again').evaluate().length}',
      );
      expect(spinner, 1);
      expect(service.resolveCalls, 1);
      expect(find.text('Try Again'), findsNothing);
      await dispose(tester);
    }
  });

  testWidgets('changing a PDF form field then leaving the viewer', (tester) async {
    final pdf = sf.PdfDocument();
    final page = pdf.pages.add();
    pdf.form.fields.add(
      sf.PdfTextBoxField(page, 'Sample', const Rect.fromLTWH(40, 70, 220, 40))..text = 'Original',
    );
    final bytes = Uint8List.fromList(pdf.saveSync());
    pdf.dispose();
    final service = SaveService();
    await openSaveViewer(tester, service, pdfBytes: bytes);
    await settle(tester);
    final field = viewer(tester).controller!.getFormFields().single as PdfTextFormField;
    field.text = 'Changed';
    await tester.pump();
    print(
      'AUDIT form field="${field.text}" dirty=${find.byTooltip('Save Annotations').evaluate().length}',
    );
    expect(field.text, 'Changed');
    expect(find.byTooltip('Save Annotations'), findsNothing);
    await tester.pageBack();
    await settle(tester);
    expect(service.saved, isEmpty);
    await tester.tap(find.text('Open'));
    await settle(tester);
    expect(
      (viewer(tester).controller!.getFormFields().single as PdfTextFormField).text,
      'Original',
    );
    await dispose(tester);
  });

  testWidgets('reloading a completed PDF search leaves a stale search strip', (tester) async {
    await openSaveViewer(tester, SaveService());
    await choose(tester, 'Search in Document');
    await tester.enterText(find.byType(TextField), 'Save');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await settle(tester);
    expect(find.text('1 of 1'), findsOneWidget);
    await choose(tester, 'Reload Document');
    await settle(tester);
    print(
      'AUDIT search after reload strip=${find.text('Search: "Save"').evaluate().length} '
      'running=${find.text('Searching…').evaluate().length} old=${find.text('1 of 1').evaluate().length}',
    );
    expect(find.text('Search: "Save"'), findsOneWidget);
    expect(find.text('1 of 1'), findsOneWidget);
    await dispose(tester);
  });

  testWidgets('undo with empty history marks a clean PDF dirty', (tester) async {
    await openSaveViewer(tester, SaveService());
    await tester.tap(find.byTooltip('Annotation Tools'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('Sticky Note / Comment'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(viewer(tester).controller!.getAnnotations(), isEmpty);
    expect(find.byTooltip('Save Annotations'), findsNothing);
    await tester.tap(find.byTooltip('Undo'));
    await tester.pump();
    print(
      'AUDIT empty undo dirty=${find.byTooltip('Save Annotations').evaluate().length} annotations=${viewer(tester).controller!.getAnnotations().length}',
    );
    expect(find.byTooltip('Save Annotations'), findsOneWidget);
    expect(viewer(tester).controller!.getAnnotations(), isEmpty);
    await dispose(tester);
  });
  testWidgets('an in-flight storage write can recreate a reverted derivative', (tester) async {
    final service = RevertRaceService();
    await openSaveViewer(tester, service);
    final controller = viewer(tester).controller!;
    for (var index = 0; index < 2; index++) {
      controller.addAnnotation(
        StickyNoteAnnotation(
          text: 'Race note $index',
          pageNumber: 1,
          position: Offset(25.0 + index * 25, 45.0),
          icon: PdfStickyNoteIcon.note,
        ),
      );
      if (index == 1) service.gate = Completer<void>();
      await tester.pump();
      await tester.tap(find.byTooltip('Save Annotations'));
      await settle(tester);
    }
    expect(service.saved, hasLength(2));
    expect(service.derivative, isNotNull);

    tester.widget<PopupMenuButton<String>>(find.byType(PopupMenuButton<String>)).onSelected!(
      'revert_original',
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.text('Revert'));
    await settle(tester);
    expect(service.revertCalls, 1);
    expect(service.derivative, isNull);

    service.gate!.complete();
    await settle(tester);
    final recreated = sf.PdfDocument(inputBytes: service.derivative!);
    print(
      'AUDIT revert derivative recreated with ${recreated.pages[0].annotations.count} annotations',
    );
    expect(recreated.pages[0].annotations.count, 2);
    recreated.dispose();
    await dispose(tester);
  });
}
```

</details>
