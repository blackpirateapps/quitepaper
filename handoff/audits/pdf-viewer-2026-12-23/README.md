# PDF viewer audit · December 23, 2026

Audited Quiet Paper `main` at `d497341`. The audit covered the canonical
`qp://document` viewer, its note-card and search entry points, navigation,
annotations, form values, thumbnails, search, load errors, and export and
OCR integration. [November's viewer audit](../pdf-viewer-stress-2026-11-16/README.md)
provides historical context. December timings use a different workload and
measurement boundary.

## Findings

| ID | Priority | Evidence | Issue |
| --- | --- | --- | --- |
| [PV-01](#pv-01--reload-can-discard-unsaved-annotations) | High if reproduced on device | Widget probe, Linux control retained edits | Reload loses unsaved annotations in the widget probe |
| [PV-02](#pv-02--pdf-form-edits-are-lost-on-close) | High | Widget probe | PDF form edits are lost on close |
| [PV-03](#pv-03--missing-and-locked-note-cards-open-an-endless-spinner) | Medium | Widget probe | Missing and locked note cards open an endless spinner |
| [PV-04](#pv-04--reload-keeps-stale-search-results) | Medium | Widget probe | Reload keeps stale search results |
| [PV-05](#pv-05--undo-can-dirty-an-untouched-pdf) | Low | Widget probe | Undo can dirty an untouched PDF |
| [PV-06](#pv-06--revert-can-race-a-pending-save) | High | Gated widget probe | Revert can race a pending save |
| [PV-07](#pv-07--annotation-storage-can-report-a-misleading-recovery) | High | Code review | Annotation storage can report a misleading recovery |
| [PV-08](#pv-08--thumbnail-invalidation-waits-for-unrelated-writes) | Medium | Code review | Thumbnail invalidation waits for unrelated writes |
| [PV-09](#pv-09--pdf-search-ignores-quiet-paper-ocr-text) | Medium | Code review and scan control | PDF search ignores Quiet Paper OCR text |
| [PV-10](#pv-10--export-can-overwrite-a-fallback-file-or-open-share-after-an-error) | Medium | Code review | Export can overwrite a fallback file or open Share after an error |
| [PV-11](#pv-11--cache-size-grows-with-the-reading-session) | Medium | Code review and RSS sampling | Cache size grows with the reading session |
| [PV-12](#pv-12--cold-thumbnails-delay-the-main-page-raster) | Medium | Native Linux profile | Cold thumbnails delay the main page raster |
| [PV-13](#pv-13--temporary-pdf-files-rely-on-normal-renderer-cleanup) | Medium | Code review and synthetic runtime observation | Temporary PDF files rely on normal renderer cleanup |
| [PV-14](#pv-14--long-document-text-search-can-stay-incomplete-for-seconds) | Medium | Native Linux profile | Long-document text search can stay incomplete for seconds |

Each widget probe used the real viewer screen, Syncfusion Dart document
model, controller and serializer. The probes substituted native rendering
and, where indicated, the document service. Code-review entries identify
specific paths and remaining verification work. See the
[benchmark and stress results](benchmark.md) for workload, timings and limits.

### PV-01 · Reload can discard unsaved annotations

Open a clean PDF, add a sticky note, and choose **Reload Document** before
saving. The action immediately replaces the live source using the last
persisted bytes. In the widget probe the replacement showed **Document
Unavailable**. The live annotation list dropped from one to zero while
**Save Annotations** remained visible. Closing the route and reopening
showed zero annotations and the storage fake recorded zero writes. On
native Linux, the replacement viewer retained the annotation and normal
Back persisted it. Reopening kept one annotation. The discrepancy limits
the finding to the widget path until a device reproduction establishes
otherwise. **Run / Regenerate OCR** calls the same reload after its await.
The OCR variant was traced in code.

**Suggested fix.** Put source replacement behind one save/discard/cancel
flow. Preserve the old viewer on save failure and update dirty state with the
source revision. Update OCR metadata independently of the PDF canvas.

[Reload action](../../../lib/core/documents/presentation/document_viewer_screen.dart#L1572) ·
[Source replacement](../../../lib/core/documents/presentation/document_viewer_screen.dart#L200) ·
[OCR-triggered reload](../../../lib/core/documents/presentation/document_viewer_screen.dart#L845)

### PV-02 · PDF form edits are lost on close

Open a PDF with an AcroForm text field, change its value, leave the viewer,
and reopen. In the probe, changing the field through the viewer model changed
`Original` to `Changed`. No dirty indicator appeared, Back made zero storage
writes, and reopen showed `Original`. The viewer subscribes to annotation
mutations while form changes have their own callback.

**Suggested fix.** Include supported form edits in the revision-tracked
save/export path and cover text, checkbox, radio and dropdown fields in
reopen tests. Disable editing explicitly for PDFs where persistence is
unavailable.

[Mutation hooks](../../../lib/core/documents/presentation/document_viewer_screen.dart#L1973) ·
[Dirty and save logic](../../../lib/core/documents/presentation/document_viewer_screen.dart#L636)

### PV-03 · Missing and locked note cards open an endless spinner

Let an embedded PDF card finish resolving a missing or locked document and
tap its title. Both simulated states showed **Decrypting document...** after
the viewer opened. The resolver ran once for the card and zero times for the
viewer. The viewer showed no **Try Again** action. Its initializer leaves
`_isLoading` true for an already-resolved unavailable state.

**Suggested fix.** Render the supplied unavailable state immediately with its
recovery action. Re-resolve when the supplied state is transient. Cover
locked, missing, download-required and subsequent retry through the card.

[Card entry point](../../../lib/core/documents/presentation/quiet_document_card.dart#L219) ·
[Viewer initializer](../../../lib/core/documents/presentation/document_viewer_screen.dart#L162) ·
[Loading branch](../../../lib/core/documents/presentation/document_viewer_screen.dart#L1747)

### PV-04 · Reload keeps stale search results

Search a one-page PDF for `Save` and wait for **1 of 1**. Choose
**Reload Document**. The new viewer appears with the old **Search: "Save"**
and **1 of 1** strip. The viewer instance is replaced while the screen retains
its prior query and result.

**Suggested fix.** Clear the search state and detach its listener before
source replacement, or restart the query on the newly loaded PDF and mark
the old counts obsolete. Cover both unchanged bytes and a changed PDF.

[Search state](../../../lib/core/documents/presentation/document_viewer_screen.dart#L480) ·
[Source replacement](../../../lib/core/documents/presentation/document_viewer_screen.dart#L200)

### PV-05 · Undo can dirty an untouched PDF

Open a pristine PDF, switch to **Sticky Note / Comment**, and press **Undo**
without making an edit. The Undo and Redo handlers mark the document dirty
after calling the history controller, including a no-op.

**Suggested fix.** Use the controller's history state to disable unavailable
commands. Mark dirty only when the document actually changes.

[Undo and Redo handlers](../../../lib/core/documents/presentation/document_viewer_screen.dart#L1819)

### PV-06 · Revert can race a pending save

After a prior save has created a derivative, a second dirty snapshot can
still be persisting when the reader chooses **Revert to Original Document**.
Revert deletes the derivative and reports success independently of
`_pendingAnnotationSave`. A write completing after deletion can recreate
the derivative and restore the annotated state. The gated probe saved
one annotation, started saving a two-annotation snapshot, confirmed the
revert, and observed the derivative disappear. Releasing the pending
storage write recreated a serialized PDF with both annotations.

**Suggested fix.** Serialize save, revert, and source replacement through one
document operation. Give the revert a defined ordering against an in-flight
write and assert that reopening after a successful revert shows the original.

[Save completion](../../../lib/core/documents/presentation/document_viewer_screen.dart#L643) ·
[Revert handler](../../../lib/core/documents/presentation/document_viewer_screen.dart#L742) ·
[Derivative write and delete](../../../lib/core/documents/document_service.dart#L685)

### PV-07 · Annotation storage can report a misleading recovery

Saving a derivative writes directly to its final path. An interrupted overwrite
can replace the previously good file with a partial one. A read/decryption
error becomes a null derivative and the viewer silently opens the original.
The delete helper also absorbs filesystem errors, so the viewer can report
a successful revert while a derivative still exists. Forced process exit
and filesystem-failure cases remain untested.

**Suggested fix.** Write a sibling temporary file and atomically replace the
derivative after a successful flush. Distinguish absent, unreadable and
invalid derivatives in the resolver, preserve the original as a recovery
option, and propagate deletion failure to the revert UI.

[Derivative persistence](../../../lib/core/documents/document_storage.dart#L74) ·
[Derivative deletion](../../../lib/core/documents/document_storage.dart#L124) ·
[Derivative resolution](../../../lib/core/documents/document_service.dart#L653)

### PV-08 · Thumbnail invalidation waits for unrelated writes

Invalidating one document's thumbnails waits for every disk write already
queued in the shared thumbnail service. A subsequent thumbnail request for
the invalidated document waits for that deletion to finish. A large
thumbnail batch for document A can therefore delay save/revert thumbnails
for document B. This ordering follows from the global pending-write list.
Cross-document latency was unmeasured.

**Suggested fix.** Track pending writes by document and generation. Drain
the invalidated document's writes while preserving the existing generation
guards, and test two documents with independent write gates.

[Global write barrier](../../../lib/core/documents/pdf_thumbnail_service.dart#L45) ·
[Request deletion gate](../../../lib/core/documents/pdf_thumbnail_service.dart#L128) ·
[Invalidation](../../../lib/core/documents/pdf_thumbnail_service.dart#L261)

### PV-09 · PDF search ignores Quiet Paper OCR text

The header can say **Searchable (OCR)**, but **Search in Document** queries
only the embedded PDF text layer through Syncfusion. Quiet Paper exposes its
OCR text separately. The native image-only scan returned zero PDF-text
matches for a word visible on every page. That fixture had no OCR records.
The mismatch on an OCR-completed scan follows from the two code paths.

**Suggested fix.** Search Quiet Paper's page-indexed OCR results when an
embedded text layer is absent, and link results to the corresponding page.
Alternatively label the two search scopes and link to OCR search from the
empty-result state.

[PDF search](../../../lib/core/documents/presentation/document_viewer_screen.dart#L480) ·
[OCR viewer](../../../lib/core/documents/presentation/document_viewer_screen.dart#L804) ·
[OCR badge](../../../lib/core/documents/presentation/document_viewer_screen.dart#L1370)

### PV-10 · Export can overwrite a fallback file or open Share after an error

On a picker exception, Save PDF uses a title-derived filename in Downloads
and writes without a collision check. An existing same-name file can be
replaced without picker confirmation. The outer catch opens the Share flow
after any error, including a destination write failure. The focused suite
covers normal cancellation, confirmed desktop overwrite, and fallback
creation. Fallback collisions and failure-to-share transitions were traced
in code.

**Suggested fix.** Distinguish an unavailable picker from action errors,
confirm or choose a distinct fallback filename, and offer Share as an
explicit recovery action with a readable error.

[Export and fallback](../../../lib/core/documents/presentation/document_viewer_screen.dart#L908)

### PV-11 · Cache size grows with the reading session

The document service retains decrypted originals and derivatives by document
ID. The thumbnail provider retains PNGs by document and page. Closing a
viewer does not bound either cache. Linux RSS observations include the Flutter
engine, native raster buffers, file data and the audit harness. They do not
attribute the observed growth to a single owner.

**Suggested fix.** Set independent byte budgets for decrypted PDF bytes and
thumbnail PNGs. Evict least-recently-used entries outside active documents,
record hit rates and evictions, and test a sequence of different
near-limit PDFs plus an idle/reopen control.

[PDF byte caches](../../../lib/core/documents/document_storage.dart#L176) ·
[Thumbnail cache](../../../lib/core/documents/pdf_thumbnail_service.dart#L29) ·
[Viewer disposal](../../../lib/core/documents/presentation/document_viewer_screen.dart#L264)


### PV-12 · Cold thumbnails delay the main page raster

On the same 500-page PDF and 16 jump targets, main-page raster median was
259.5 ms with the sidebar closed, 825 ms with the sidebar open and cold,
and 223.5 ms with the sidebar open and warm. The page number changed much
earlier. Ten captured frames exceeded 16.7 ms in build or raster in the
cold-sidebar batch. See the [benchmark](benchmark.md) for sample order and
the frame and raster definitions.

**Suggested fix.** Schedule main-page raster work ahead of sidebar jobs.
Bound thumbnail concurrency, cancel queued jobs as tiles leave the viewport,
and keep the native PDF handle and dimensions available for a bounded
session across nearby requests. Profile native PDF open, size queries, PNG
encoding, and disk writes separately before choosing an optimization.

[Sidebar tile requests](../../../lib/core/documents/presentation/widgets/pdf_thumbnail_sidebar.dart#L173) ·
[Shared thumbnail raster sessions](../../../lib/core/pdf/syncfusion_pdf_page_renderer.dart#L29)

### PV-13 · Temporary PDF files rely on normal renderer cleanup

During the Linux run the main viewer and the thumbnail renderer each
materialized the synthetic source PDF in a separate temporary directory.
They use renderer-close cleanup. Interrupted processes can skip that
cleanup. The baseline harness exited with a viewer still open after its
search deadline. Its isolated scratch directory retained one 834,965-byte
synthetic PDF. Completed route closures left empty temporary directories. This concerns local scratch lifetime while viewing
documents from Quiet Paper storage.

**Suggested fix.** Prefer native in-memory loading where supported. For a
file-backed renderer use a private app cache, clean files and directories
on every close path, and scavenge abandoned renderer sessions at startup
without touching active sessions.

[Quiet Paper thumbnail scratch lifecycle](../../../lib/core/pdf/syncfusion_pdf_page_renderer.dart#L184) ·
[Main viewer source wiring](../../../lib/core/documents/presentation/document_viewer_screen.dart#L1907)


### PV-14 · Long-document text search can stay incomplete for seconds

On a 500-page vector document with one occurrence per page, a fresh Linux
profile process first reported a match after 6.089 seconds. After
15.002 seconds it had counted 265 of 500 expected matches and still
reported an incomplete search. The baseline run also crossed the
15-second deadline. The app's result strip switches immediately from
**Searching…** to a count of matches seen so far, without showing that
the total is provisional.

**Suggested fix.** Keep the searching status visible alongside the
incremental count until completion. Profile search startup and
per-page extraction independently, and compare cached page text or
batch search against a fixed search workload.

[Search result strip](../../../lib/core/documents/presentation/document_viewer_screen.dart#L2148) ·
[Search benchmarks](benchmark.md#search-scan-navigation-and-thumbnail-cache)
