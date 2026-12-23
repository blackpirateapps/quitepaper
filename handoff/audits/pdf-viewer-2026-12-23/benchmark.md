# PDF viewer benchmark and stress results

Source `d497341` on `main`. Fedora Linux 44 x86-64, AMD Ryzen 3 7330U
with Radeon graphics, 15 GiB RAM, Wayland, native Flutter profile AOT
with Impeller/OpenGL, Flutter 3.47.2 and Dart 3.13.2. The lockfile pinned
`syncfusion_flutter_pdfviewer` 33.2.13 and `syncfusion_pdfviewer_linux`
33.2.15. The test requested a 1180 × 680 logical window. The follow-up
recorded a 1,344 × 1,472 physical Flutter viewport at device pixel ratio
2.0 under Wayland tiling. The baseline logged the same ratio and omitted
numeric viewport dimensions. [Dependency lockfile](../../../pubspec.lock#L1734)

## Workload and timing

The harness opened the real `DocumentViewerScreen` through a Navigator route.
It used an in-memory Drift database, a temporary encrypted document store,
synthetic keys and PDFs, real PDFium rendering, and real encrypted thumbnail
persistence. Fixtures were imported and cached in memory before timing. The
notebook, Downloads, sync endpoints and OCR engines were outside the workload.

| Fixture | Pages | PDF bytes | Content |
| --- | ---: | ---: | --- |
| Small vector | 4 | 8,431 | Searchable text |
| Long vector | 500 | 834,965 | 27 text objects per page, landscape every 20th page |
| Image-only scan | 40 | 9,598,763 | Unique 1,440 × 1,920 synthetic RGB images with burned-in text |
| Malformed | 1 metadata page | 27 | A PDF header followed by invalid contents |

- **Open to ready** begins at route push and ends when the viewer reports
  the expected page count and mounts the Go to page action.
- **Open to raster** ends when page 1 contains a populated `RawImage`
  from its PDF page widget. **Jump to raster** begins at the controller
  request and applies the same check to the target page. These metrics
  sample widget state roughly every 12 ms and do not time physical display
  presentation.
- **Jump to state** ends when the controller reports the destination page.
  Jumps were paced by 140 ms after a raster appeared. Pacing is outside the
  individual jump latencies. Build and raster durations are Flutter
  `FrameTiming` samples, using nearest-rank p95. Counts over 16.7 ms refer
  to either build or raster crossing that threshold.
- **RSS** is whole-process resident memory. Fixture generation, the Flutter
  engine, GPU driver mappings, native allocations, caches and test
  instrumentation can all contribute. RSS is a pressure signal. A heap
  profile or a longer controlled retention run is needed to establish a leak.

## Open latency

Three sidebar-closed opens per fixture, interleaved small → long → scan in
one process. Figures are in milliseconds. Run 1 is the first open of that
fixture in the process, after fixture creation. No cold disk/decrypt or app
start latency was measured.

| Fixture | Ready samples | Ready median | Raster samples | Raster median |
| --- | --- | ---: | --- | ---: |
| Small vector | 350, 134, 124 | 134 | 644, 339, 331 | 339 |
| Long vector | 384, 300, 349 | 349 | 624, 508, 554 | 554 |
| Image-only scan | 301, 298, 256 | 298 | 546, 522, 507 | 522 |

## Long-document navigation

Three sequential routes used the same 500-page document and jump order.
The sidebar-closed batch ran first. The first sidebar-open batch populated
its cache. The second sidebar-open batch replayed the same list with the
same service instance and on-disk files.

| Sidebar | Samples | State median / p95 | Raster median / p95 | Build / raster frame p95 | Frames >16.7 ms | End RSS |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Closed | 16 | 41 / 58 ms | 259.5 / 286 ms | 8.78 / 1.28 ms | 0/125 | 1,140 MiB |
| Open, initially cold | 16 | 48.5 / 95 ms | 825 / 1,373 ms | 18.95 / 2.36 ms | 10/140 | 1,442 MiB |
| Open, warm replay | 16 | 41 / 65 ms | 223.5 / 261 ms | 9.97 / 1.32 ms | 0/145 | 1,763 MiB |

The cold sidebar increased median time to the destination raster by about
3.2× relative to the closed batch. The sidebar was cold at the first open.
Some later targets shared cached tiles or neighboring viewports. Batch order,
accumulated memory and initial raster caches limit the comparison. With 16
samples, nearest-rank p95 is the largest sample.

Jump targets were `250, 499, 19, 400, 2, 333, 75, 500, 148, 21, 287, 61,
211, 88, 456, 1`. Recorded raster milliseconds in that order:

| Sidebar | Raw samples |
| --- | --- |
| Closed | 286, 244, 238, 276, 242, 261, 236, 194, 271, 276, 264, 264, 263, 251, 258, 200 |
| Open, initially cold | 1,277, 1,363, 763, 395, 231, 838, 363, 224, 812, 279, 1,373, 1,357, 1,292, 1,315, 1,373, 185 |
| Open, warm replay | 261, 208, 233, 226, 232, 249, 217, 229, 224, 218, 220, 223, 225, 220, 223, 198 |

The first-page raster of those routes took 557, 1,494 and 496 ms
respectively. RSS was 335 MiB at idle after fixture setup and 694 MiB
at first raster on the final scan open of the nine-open series.
Peak RSS was 1,808 MiB on the baseline run. The search harness stopped
that run after 15 seconds without a completion flag on a 500-page
positive query. The initial run recorded no uncaught Flutter errors
before that deadline. See the follow-up below for the actual match count.

## Search, scan navigation and thumbnail cache

This follow-up started in a fresh profile process. It collected a partial
result when search crossed the 15-second budget, then continued through
the rest of the workload.

| Operation | Result |
| --- | --- |
| Long vector search for `needle` | First match reported at **6,089 ms**. At 15,002 ms, **265 of 500** expected matches had been counted and completion was still false. |
| Long vector no-match search | Completed in 36 ms with zero matches, immediately after the positive query was cancelled. The process and document were already warm. |
| Image-only scan search for a visible word | Completed in 137 ms with zero embedded-text matches. |
| 10 image-only scan jumps | Raster median **445 ms**, p95 **477 ms**. Build and raster p95 **4.96 / 1.53 ms**, 0/69 frames over 16.7 ms. |
| 24 zoom commands on the scan | Eight 200% → 500% → 100% cycles, final 100%. **3,549 ms** includes 75 ms spacing and the final 1,100 ms frame collection window. Build and raster p95 **2.59 / 0.94 ms**, 0/110 frames over 16.7 ms. |
| Malformed input | **Document Unavailable** and **Try Again** mounted in 86 ms. |
| Process memory | 325 MiB initial, 784 MiB after scan jumps, 878 MiB after zoom, 932 MiB at end, 1,092 MiB peak. Process completed with zero captured Flutter errors. |

The image-only scan jumps targeted `22, 39, 7, 31, 3, 40, 1, 14, 38, 2`.
Raster sample milliseconds were `477, 464, 445, 462, 445, 293, 290, 455,
379, 376`. The zoom probe waited for the controller value and sampled
render frame timings. High-resolution tile completion was outside its
assertion.

The thumbnail service was called directly with 40 distinct pages, in
batches of four concurrent requests. The cold pass began after deleting
the document's thumbnail cache. The disk pass cleared the service's memory
cache. The memory pass reused the objects returned by the disk pass. All
tiers returned 40 PNGs totaling 5,479,897 bytes.

| Tier | Time to all 40 PNGs | Including pending disk writes |
| --- | ---: | ---: |
| Cold raster | 2,205 ms | 2,218 ms |
| Encrypted disk | 321 ms | 321 ms |
| Memory | <1 ms | <1 ms |

## Annotation persistence

A separate native profile process opened the small fixture, inserted 100
sticky notes through the public viewer controller across all four pages,
then invoked Save Annotations and reopened the document. The 100 synchronous
controller calls took **4 ms**. Save took **57 ms** from the toolbar callback
to removal of the dirty action and wrote an 11,508-byte PDF derivative.
The reopened viewer contained **100 annotations**. The 4 ms excludes
annotation placement gestures and subsequent frame work. This run produced
zero captured Flutter errors.

In the native reload control, a single unsaved annotation survived the
replacement viewer and was persisted by normal Back. Reopening retained
one annotation. An earlier harness sampled the old viewer before replacement
and forced a route pop, so that sample is excluded from the reload conclusion.
The separate widget probe observed a load error and discarded its unsaved note
with a fake native raster platform. [Reload finding](README.md#pv-01--reload-can-discard-unsaved-annotations)

## Recommended performance work

1. Prioritize the main canvas over cold thumbnails. Add a bounded queue,
   discard obsolete queued tiles and reuse an open native handle and page
   dimensions across nearby requests. Measure fresh-process closed/open
   pairs in both orders. Use 500 ms p95 to destination raster on this
   machine and fixture as a proposed target.
2. Record incremental PDF load, method-channel and native page render,
   thumbnail encoding, and cache write times. Add memory samples after
   repeated close and a quiescent interval, then attribute retention using
   Dart heap and native allocation profiles. Apply byte budgets to
   app-level caches and separately examine Syncfusion raster lifetimes.
3. Profile search separately from startup text extraction. Stream an
   explicit incomplete count, keep cancellation responsive, and evaluate a
   bounded page text index or a faster batch search in the PDF backend.
   Compare first-hit and completion latency on fresh documents. Use 1 second
   to first hit and 5 seconds to completion on this fixture as initial
   targets.
4. Add a release-device benchmark with one ordinary text PDF, scanned
   pages near the import size limit, and a text-heavy long document.
   Capture first raster, completed search, rapid scrubbing and pinch,
   and compare against the same fixtures on Linux.

## Quality validation and limits

- `flutter analyze` found no issues.
- 88 existing focused tests passed. This included the thumbnail stress
  test with 2,500 requests over 250 pages and encrypted disk reloads. That
  test uses a fake rasterizer. Test fixtures emit font capability messages
  and exercise intentional failure paths including renderer load failure,
  the export picker fallback and a deliberately invalid thumbnail cache.
- Six separate observational widget probes passed. They assert the observed behaviors, including failures
  of the application workflow. A passing audit assertion confirms the
  observation. [Audit probe replay](replay.md#widget-probes)
- Physical Android/iOS, screen readers, real system share and print
  dialogs, live cloud download, OCR generation, and production release
  latency were outside this run. Existing focused widget tests cover
  password cancel, retry and unlock with a fake platform renderer.
  Simulated layout coverage does not validate native mobile input.
- Controller-driven jumps and zooms measure viewer work. Gesture routing
  latency and export/share dialog timing remain unmeasured.

The focused suite used the following selection. The full suite was omitted.

```bash
flutter test --reporter expanded \
  test/documents/document_viewer_*.dart \
  test/documents/pdf_thumbnail_*.dart \
  test/documents/pdf_raster_policy_test.dart \
  test/documents/annotation_flattener_test.dart \
  test/documents/annotation_models_test.dart \
  test/documents/annotation_text_selection_test.dart \
  test/pdf/syncfusion_pdf_page_renderer_test.dart \
  test/attachments/attachment_viewer_screen_test.dart \
  test/attachments/attachment_viewer_cloud_only_test.dart
```
