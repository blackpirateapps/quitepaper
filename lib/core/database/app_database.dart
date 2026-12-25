import '../../features/tasks/domain/task_document.dart';
import 'watched_import_schema.dart';
import '../../features/email_import/domain/note_import_source.dart';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import '../search/search_index_projection.dart';
import '../search/search_models.dart';
import '../search/search_tokenizer.dart';
import '../utils/platform_layout_helper.dart';
import '../utils/tag_parser.dart';
import 'connection/connection.dart' as conn;
import 'tables/attachment_ocr_pages_table.dart';
import 'tables/attachment_variants_table.dart';
import 'tables/attachments_table.dart';
import 'tables/document_annotations_table.dart';
import 'tables/document_ocr_pages_table.dart';
import 'tables/documents_table.dart';
import 'tables/note_links_table.dart';
import 'tables/note_tags_table.dart';
import 'tables/note_versions_table.dart';
import 'tables/notes_table.dart';
import 'tables/note_templates_table.dart';
import 'tables/place_aliases_table.dart';
import 'tables/quick_capture_drafts_table.dart';
import 'tables/sync_conflicts_table.dart';
import 'tables/sync_metadata_table.dart';
import 'tables/sync_queue_table.dart';
import 'tables/tags_table.dart';
import '../note_links/note_link_extractor.dart';
import '../note_links/note_link_models.dart';
import '../journal/application/journal_metadata_service.dart';
import '../../features/notes/domain/note_model.dart';
import '../../features/tags/domain/tag_model.dart';
import '../../features/tags/domain/tag_path.dart';
import '../ocr/ocr_models.dart';
import '../storage/cloud_storage_models.dart';

part 'app_database.g.dart';
part 'task_index.dart';

class NoteWithTags {
  const NoteWithTags({required this.note, required this.tags});

  final NoteEntity note;
  final List<TagEntity> tags;

  List<String> get tagNames => tags.map((t) => t.name).toList();
}

class TagWithCount {
  const TagWithCount({
    required this.tag,
    required this.noteCount,
    this.isImplicit = false,
  });

  final TagEntity tag;
  final int noteCount;
  final bool isImplicit;

  String get id => tag.id;
  String get name => tag.name;
  String? get icon => tag.icon;
  String? get color => tag.color;
  bool get isPinned => tag.isPinned;
  int get pinnedOrder => tag.pinnedOrder;
  DateTime? get createdAt => tag.createdAt;
  DateTime? get updatedAt => tag.updatedAt;
}

@DriftDatabase(
  tables: [
    NotesTable,
    TagsTable,
    NoteTagsTable,
    SyncMetadataTable,
    SyncQueueTable,
    AttachmentsTable,
    AttachmentVariantsTable,
    AttachmentOcrPagesTable,
    NoteVersionsTable,
    DocumentsTable,
    DocumentOcrPagesTable,
    DocumentAnnotationsTable,
    SyncConflictsTable,
    NoteLinksTable,
    PlaceAliasesTable,
    QuickCaptureDraftsTable,
    NoteTemplatesTable,
    TemplateFavoritesTable,
  ],
)
class AppDatabase extends _$AppDatabase {
  AppDatabase([QueryExecutor? executor])
    : super(executor ?? conn.openConnection());

  AppDatabase.memory() : super(conn.openInMemoryConnection());

  @override
  int get schemaVersion => 27;

  Future<void> _createEmailImportTables() async {
    await customStatement(
      'CREATE TABLE IF NOT EXISTS note_import_source_index (note_id TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE, identity TEXT NOT NULL, raw_hash TEXT, fingerprint TEXT NOT NULL, message_id TEXT, PRIMARY KEY(note_id, identity))',
    );
    for (final key in ['raw_hash', 'fingerprint', 'message_id']) {
      await customStatement(
        'CREATE INDEX IF NOT EXISTS email_source_${key}_idx ON note_import_source_index ($key)',
      );
    }
    // Durable write-ahead list of *new* asset IDs; contains no email content.
    await customStatement(
      'CREATE TABLE IF NOT EXISTS email_import_preparations (asset_id TEXT PRIMARY KEY)',
    );
  }

  Future<void> _indexImportSources(
    String noteId,
    List<NoteImportSource> sources,
  ) async {
    await customStatement(
      'DELETE FROM note_import_source_index WHERE note_id = ?',
      [noteId],
    );
    for (final source in sources) {
      await customStatement(
        'INSERT INTO note_import_source_index (note_id, identity, raw_hash, fingerprint, message_id) VALUES (?, ?, ?, ?, ?)',
        [
          noteId,
          source.identity,
          source.rawHash,
          source.fingerprint,
          source.messageId,
        ],
      );
    }
  }

  Future<void> mergeImportSources(
    String noteId,
    List<NoteImportSource> incoming,
  ) => transaction(() async {
    final row = (await getNoteWithTags(noteId))?.note;
    if (row == null) return;
    final sources = NoteImportSource.union([
      ...NoteImportSource.decode(row.importSources),
      ...incoming,
    ]);
    final encoded = jsonEncode(sources.map((s) => s.toJson()).toList());
    if (encoded == row.importSources) return;
    await (update(notesTable)..where((n) => n.id.equals(noteId))).write(
      NotesTableCompanion(
        importSources: Value(encoded),
        isDirty: const Value(true),
      ),
    );
    await _indexImportSources(noteId, sources);
  });

  Future<void> rebuildImportSourceIndex() => transaction(() async {
    await customStatement('DELETE FROM note_import_source_index');
    final rows = await (select(
      notesTable,
    )..where((n) => n.importSources.isNotValue('[]'))).get();
    for (final row in rows) {
      await _indexImportSources(
        row.id,
        NoteImportSource.decode(row.importSources),
      );
    }
  });

  Future<List<({String noteId, bool exact})>> findEmailDuplicates({
    String? rawHash,
    required String fingerprint,
    String? messageId,
  }) async {
    final rows = await customSelect(
      'SELECT s.note_id, s.raw_hash, s.fingerprint FROM note_import_source_index s JOIN notes n ON n.id=s.note_id WHERE n.is_trashed=0 AND n.deleted_at IS NULL AND (s.raw_hash=? OR s.fingerprint=? OR s.message_id=?)',
      variables: [
        Variable<String>(rawHash ?? ''),
        Variable<String>(fingerprint),
        Variable<String>(messageId ?? ''),
      ],
    ).get();
    return rows
        .map(
          (r) => (
            noteId: r.read<String>('note_id'),
            exact:
                (rawHash != null &&
                    r.readNullable<String>('raw_hash') == rawHash) ||
                r.read<String>('fingerprint') == fingerprint,
          ),
        )
        .toList();
  }

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (m) async {
      await m.createAll();
      await _createEmailImportTables();
      await createTaskIndex();
      for (final sql in watchedImportSchema) {
        await customStatement(sql);
      }
      await _createFts5TablesAndTriggers();
    },
    onUpgrade: (m, from, to) async {
      if (from < 2) {
        await _addColumnSafely(m, notesTable, notesTable.isArchived);
        await _addColumnSafely(m, notesTable, notesTable.isTrashed);
        await _addColumnSafely(m, notesTable, notesTable.deletedAt);
      }
      if (from < 3) {
        await _addColumnSafely(m, notesTable, notesTable.serverRevision);
        await _addColumnSafely(m, notesTable, notesTable.isDirty);
        await _addColumnSafely(m, notesTable, notesTable.syncedAt);
        await _createTableSafely(m, syncMetadataTable);
        await _createTableSafely(m, syncQueueTable);
      }
      if (from < 4) {
        await _createTableSafely(m, attachmentsTable);
        await _createTableSafely(m, attachmentVariantsTable);
      }
      if (from < 5) {
        await _createTableSafely(m, noteVersionsTable);
      }
      if (from < 6) {
        await _createTableSafely(m, documentsTable);
      }
      if (from < 7) {
        if (from >= 6) {
          await _addColumnSafely(m, documentsTable, documentsTable.source);
          await _addColumnSafely(m, documentsTable, documentsTable.ocrState);
          await _addColumnSafely(m, documentsTable, documentsTable.ocrLanguage);
        }
        await _createTableSafely(m, documentOcrPagesTable);
      }
      if (from < 8) {
        await _createTableSafely(m, syncConflictsTable);
        if (from >= 5) {
          await _addColumnSafely(
            m,
            noteVersionsTable,
            noteVersionsTable.baseRevision,
          );
          await _addColumnSafely(
            m,
            noteVersionsTable,
            noteVersionsTable.localParentRevision,
          );
          await _addColumnSafely(
            m,
            noteVersionsTable,
            noteVersionsTable.remoteParentRevision,
          );
          await _addColumnSafely(
            m,
            noteVersionsTable,
            noteVersionsTable.mergeType,
          );
          await _addColumnSafely(
            m,
            noteVersionsTable,
            noteVersionsTable.resolutionSummary,
          );
        }
      }
      if (from < 9) {
        if (from >= 4) {
          await _addColumnSafely(
            m,
            attachmentsTable,
            attachmentsTable.ocrState,
          );
          await _addColumnSafely(
            m,
            attachmentsTable,
            attachmentsTable.ocrLanguage,
          );
        }
        await _createTableSafely(m, attachmentOcrPagesTable);
      }
      if (from < 10) {
        await _createFts5TablesAndTriggers();
        await _backfillSearchIndex();
      }
      if (from < 11) {
        if (from >= 4) {
          await _addColumnSafely(
            m,
            attachmentsTable,
            attachmentsTable.fileName,
          );
          await _addColumnSafely(m, attachmentsTable, attachmentsTable.kind);
        }
      }
      if (from < 12) {
        await _addColumnSafely(m, tagsTable, tagsTable.icon);
        await _addColumnSafely(m, tagsTable, tagsTable.color);
        await _addColumnSafely(m, tagsTable, tagsTable.isPinned);
        await _addColumnSafely(m, tagsTable, tagsTable.pinnedOrder);
        await _addColumnSafely(m, tagsTable, tagsTable.createdAt);
        await _addColumnSafely(m, tagsTable, tagsTable.updatedAt);
        await _addColumnSafely(m, tagsTable, tagsTable.isDirty);
        await _addColumnSafely(m, tagsTable, tagsTable.serverRevision);
        await _addColumnSafely(m, tagsTable, tagsTable.syncedAt);
        await _addColumnSafely(m, tagsTable, tagsTable.isDeleted);
        await _addColumnSafely(m, tagsTable, tagsTable.deletedAt);
      }
      if (from < 13) {
        await _createTableSafely(m, noteLinksTable);
      }
      if (from < 14) {
        await _addColumnSafely(m, notesTable, notesTable.journalDate);
      }
      if (from < 15) {
        await _addColumnSafely(m, notesTable, notesTable.shareId);
        await _addColumnSafely(m, notesTable, notesTable.shareUrl);
      }
      if (from < 16) {
        await _createTableSafely(m, documentAnnotationsTable);
      }
      if (from < 17) {
        await _createTableSafely(m, placeAliasesTable);
      }
      if (from < 18) {
        // Per-tag ("local") note pinning: authoritative set of tags each
        // note is pinned within, plus a denormalized flag on the join row.
        await _addColumnSafely(m, notesTable, notesTable.pinnedTags);
        await _addColumnSafely(m, noteTagsTable, noteTagsTable.isPinned);
      }
      if (from < 19) {
        // OCR synchronization & conflict detection columns
        await _addColumnSafely(
          m,
          documentOcrPagesTable,
          documentOcrPagesTable.revision,
        );
        await _addColumnSafely(
          m,
          documentOcrPagesTable,
          documentOcrPagesTable.baseRevision,
        );
        await _addColumnSafely(
          m,
          documentOcrPagesTable,
          documentOcrPagesTable.isDirty,
        );
        await _addColumnSafely(
          m,
          documentOcrPagesTable,
          documentOcrPagesTable.isDeleted,
        );
        await _addColumnSafely(
          m,
          documentOcrPagesTable,
          documentOcrPagesTable.updatedAt,
        );

        await _addColumnSafely(
          m,
          attachmentOcrPagesTable,
          attachmentOcrPagesTable.revision,
        );
        await _addColumnSafely(
          m,
          attachmentOcrPagesTable,
          attachmentOcrPagesTable.baseRevision,
        );
        await _addColumnSafely(
          m,
          attachmentOcrPagesTable,
          attachmentOcrPagesTable.isDirty,
        );
        await _addColumnSafely(
          m,
          attachmentOcrPagesTable,
          attachmentOcrPagesTable.isDeleted,
        );
        await _addColumnSafely(
          m,
          attachmentOcrPagesTable,
          attachmentOcrPagesTable.updatedAt,
        );

        // Backfill existing OCR page records with processed_at if updated_at is null
        await customStatement(
          'UPDATE document_ocr_pages SET updated_at = processed_at WHERE updated_at IS NULL;',
        );
        await customStatement(
          'UPDATE attachment_ocr_pages SET updated_at = processed_at WHERE updated_at IS NULL;',
        );
      }
      // Both feature branches used v21. Reconcile either v21 layout at v22.
      if (from < 22) {
        await _addColumnSafely(m, notesTable, notesTable.importSources);
        await _createEmailImportTables();
        await transaction(() async {
          await _createTableSafely(m, noteTemplatesTable);
          await _createTableSafely(m, templateFavoritesTable);
        });
      }
      if (from < 23) {
        for (final sql in watchedImportSchema) {
          await customStatement(sql);
        }
      }
      if (from < 24) {
        final columns = await customSelect(
          'PRAGMA table_info(watched_folders)',
        ).get();
        if (!columns.any((row) => row.read<String>('name') == 'file_types')) {
          await customStatement(
            """ALTER TABLE watched_folders ADD COLUMN file_types TEXT NOT NULL
            DEFAULT '["email","pdf","markdown","text","png","jpeg","webp"]'""",
          );
        }
        await customStatement('DROP INDEX IF EXISTS watched_single_root');
        await customStatement(
          'CREATE UNIQUE INDEX IF NOT EXISTS watched_folder_root ON watched_folders (vault_scope,canonical_root)',
        );
      }
      if (from < 25) {
        final columns = await customSelect(
          'PRAGMA table_info(watched_folders)',
        ).get();
        if (!columns.any((row) => row.read<String>('name') == 'display_name')) {
          await customStatement(
            "ALTER TABLE watched_folders ADD COLUMN display_name TEXT NOT NULL DEFAULT ''",
          );
        }
      }
      if (from < 20) {
        await _createTableSafely(m, quickCaptureDraftsTable);
      }
      if (from < 26) await createTaskIndex();
      if (from < 27) {
        final columns = await customSelect('PRAGMA table_info(task_index)').get();
        if (!columns.any((row) => row.read<String>('name') == 'description')) {
          await customStatement('ALTER TABLE task_index ADD COLUMN description TEXT');
          // Canonical content may have synced from a newer client already.
          await customStatement('''
            INSERT INTO task_dirty(note_id)
            SELECT id FROM notes
            WHERE (instr(content, '<!-- qp-task:v1 ') > 0 AND instr(content, ' desc=') > 0)
               OR (instr(content, '"checklist_item"') > 0 AND instr(content, '"description"') > 0)
            ON CONFLICT(note_id) DO NOTHING
          ''');
        }
      }
    },
    beforeOpen: (details) async {
      await _repairLegacyTaskQueueTriggers();
      // Defensive evolution of the unreleased schema-23 watcher tables.
      for (final table in ['watched_import_jobs', 'watched_import_receipts']) {
        final columns = await customSelect('PRAGMA table_info($table)').get();
        final names = columns.map((r) => r.read<String>('name')).toSet();
        if (!names.contains('source_root')) {
          await customStatement(
            "ALTER TABLE $table ADD COLUMN source_root TEXT NOT NULL DEFAULT ''",
          );
        }
        if (table == 'watched_import_receipts' &&
            !names.contains('source_path')) {
          await customStatement(
            "ALTER TABLE $table ADD COLUMN source_path BLOB NOT NULL DEFAULT X''",
          );
        }
      }
      await customStatement('PRAGMA foreign_keys = ON;');
      try {
        await customStatement('PRAGMA journal_mode = WAL;');
        await customStatement('PRAGMA synchronous = NORMAL;');
        await customStatement('PRAGMA busy_timeout = 5000;');
        await customStatement('PRAGMA cache_size = -16000;');
        if (PlatformLayoutHelper.isDesktopPlatform) {
          await customStatement('PRAGMA mmap_size = 268435456;');
        }
      } catch (e) {
        debugPrint('[AppDatabase] PRAGMA tuning warning: $e');
      }
      // Local, idempotent hierarchy backfill. No schema change is required:
      // existing slash-containing tag names already carry their full path.
      await _backfillTagHierarchy();
      await _createFts5TablesAndTriggers();
      await _verifySearchIndexIntegrity();
      await customStatement(
        'CREATE INDEX IF NOT EXISTS notes_lifecycle_idx ON notes (is_archived, is_trashed, is_pinned, updated_at);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS notes_deleted_idx ON notes (is_trashed, deleted_at);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS notes_dirty_idx ON notes (is_dirty);',
      );
      await customStatement(
        'CREATE UNIQUE INDEX IF NOT EXISTS notes_journal_date_unique_idx ON notes (journal_date) WHERE journal_date IS NOT NULL;',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS notes_journal_date_lookup_idx ON notes (journal_date);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS note_tags_tag_idx ON note_tags (tag_id, note_id);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS note_tags_pinned_idx ON note_tags (note_id, is_pinned);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS tags_pinned_idx ON tags (is_pinned, pinned_order);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS tags_name_idx ON tags (name);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS tags_dirty_idx ON tags (is_dirty);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS attachments_note_idx ON attachments (note_id);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS attachments_kind_idx ON attachments (kind);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS attachments_dirty_idx ON attachments (is_dirty);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS attachments_upload_state_idx ON attachments (upload_state);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS attachment_variants_att_idx ON attachment_variants (attachment_id);',
      );

      await customStatement(
        'CREATE INDEX IF NOT EXISTS note_versions_note_idx ON note_versions (note_id, version_number DESC);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS note_versions_dirty_idx ON note_versions (is_dirty);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS documents_note_idx ON documents (note_id);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS documents_dirty_idx ON documents (is_dirty);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS documents_upload_state_idx ON documents (upload_state);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS document_ocr_doc_idx ON document_ocr_pages (document_id);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS document_ocr_dirty_idx ON document_ocr_pages (is_dirty);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS document_annotations_doc_idx ON document_annotations (document_id);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS document_annotations_dirty_idx ON document_annotations (is_dirty);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS attachment_ocr_att_idx ON attachment_ocr_pages (attachment_id);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS attachment_ocr_dirty_idx ON attachment_ocr_pages (is_dirty);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS sync_conflicts_note_idx ON sync_conflicts (note_id, state);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS sync_conflicts_state_idx ON sync_conflicts (state);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS note_links_source_idx ON note_links (source_note_id);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS note_links_target_idx ON note_links (target_note_id);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS note_links_target_source_idx ON note_links (target_note_id, source_note_id);',
      );
      await customStatement(
        'CREATE INDEX IF NOT EXISTS quick_capture_drafts_updated_idx ON quick_capture_drafts (updated_at DESC);',
      );
    },
  );

  Future<void> _addColumnSafely(
    Migrator m,
    TableInfo table,
    GeneratedColumn column,
  ) async {
    try {
      final rows = await customSelect(
        'PRAGMA table_info("${table.actualTableName}");',
      ).get();
      final columnNames = rows
          .map((r) => r.read<String>('name').toLowerCase())
          .toSet();
      if (!columnNames.contains(column.name.toLowerCase())) {
        await m.addColumn(table, column);
      }
    } catch (_) {
      try {
        await m.addColumn(table, column);
      } catch (e) {
        if (!e.toString().toLowerCase().contains('duplicate column name')) {
          rethrow;
        }
      }
    }
  }

  Future<void> _createTableSafely(Migrator m, TableInfo table) async {
    try {
      final rows = await customSelect(
        'SELECT name FROM sqlite_master WHERE type="table" AND name="${table.actualTableName}";',
      ).get();
      if (rows.isEmpty) {
        await m.createTable(table);
      }
    } catch (_) {
      try {
        await m.createTable(table);
      } catch (e) {
        if (!e.toString().toLowerCase().contains('already exists')) {
          rethrow;
        }
      }
    }
  }

  // ==========================================
  // FTS5 SEARCH INDEX & RETRIEVAL OPERATIONS
  // ==========================================

  bool _needsSearchIndexRebuild = false;

  /// Whether the FTS5 search index was found empty or severely out of sync with notes on startup.
  bool get needsSearchIndexRebuild => _needsSearchIndexRebuild;

  /// Resets the background rebuild flag after an auto-repair pass has been triggered.
  void clearSearchIndexRebuildFlag() => _needsSearchIndexRebuild = false;

  /// Experimental Tasks builds can leave these triggers in the shared notebook
  /// even when the installed build has no Tasks indexer. During a note UPSERT,
  /// SQLite's outer conflict policy overrides a trigger's INSERT OR IGNORE and
  /// a second queue entry aborts the whole save. An explicit UPSERT clause keeps
  /// deduplication local to the queue insert instead.
  Future<void> _repairLegacyTaskQueueTriggers() async {
    const legacyInsert =
        'INSERT OR IGNORE INTO task_dirty(note_id) VALUES(new.id)';
    const safeInsert =
        'INSERT INTO task_dirty(note_id) VALUES(new.id) '
        'ON CONFLICT(note_id) DO NOTHING';

    await transaction(() async {
      final triggers = await customSelect(
        "SELECT name, sql FROM sqlite_master WHERE type = 'trigger' "
        "AND name IN ('task_note_insert', 'task_note_update')",
      ).get();
      for (final trigger in triggers) {
        final sql = trigger.read<String>('sql');
        if (!sql.contains(legacyInsert)) continue;
        final name = trigger.read<String>('name');
        await customStatement('DROP TRIGGER "$name"');
        // Preserve the rest of the trigger, including task-index cleanup.
        await customStatement(sql.replaceAll(legacyInsert, safeInsert));
      }
    });
  }

  /// Local, idempotent backfill for pre-hierarchy databases.
  ///
  /// Existing tags whose names already contain `/` keep their IDs, metadata,
  /// note assignments, and Markdown untouched. Only missing ancestor tag rows
  /// are inserted, marked dirty so they can propagate through normal sync.
  /// Malformed legacy tag names are deliberately left alone. The marker makes
  /// subsequent startups a cheap no-op.
  Future<void> _backfillTagHierarchy() async {
    const markerKey = 'tag_hierarchy_backfill_v1';
    try {
      final marker = await getSyncMetadata(markerKey);
      if (marker != null) return;

      final tags = await (select(
        tagsTable,
      )..where((t) => t.isDeleted.equals(false))).get();
      final existingNames = {for (final tag in tags) tag.name};
      final now = DateTime.now();
      final pending = <String>{};

      for (final tag in tags) {
        final path = TagPath.tryParse(tag.name);
        if (path == null) continue;
        for (final ancestor in path.ancestors) {
          if (existingNames.contains(ancestor.value)) continue;
          if (!pending.add(ancestor.value)) continue;
          await into(tagsTable).insert(
            TagsTableCompanion.insert(
              id: TagParser.deterministicTagId(ancestor.value),
              name: ancestor.value,
              pinnedOrder: const Value(0),
              createdAt: Value(now),
              updatedAt: Value(now),
              isDirty: const Value(true),
            ),
            mode: InsertMode.insertOrIgnore,
          );
        }
      }

      await setSyncMetadata(markerKey, '1');
    } catch (error) {
      // A failed backfill must never prevent the database from opening. The
      // marker is only written after a successful pass, so this is retried.
      debugPrint('[AppDatabase] Tag hierarchy backfill skipped: $error');
    }
  }

  /// Fast sanity check executed in beforeOpen.
  /// If active notes exist but FTS index tables are empty (e.g. wiped during app update/reinstall)
  /// or severely under-populated (<80% of active notes), marks the index for background repair.
  Future<void> _verifySearchIndexIntegrity() async {
    try {
      final ftsRows = await customSelect(
        'SELECT COUNT(*) as cnt FROM note_search_prefix;',
      ).getSingleOrNull();
      final noteRows = await customSelect(
        'SELECT COUNT(*) as cnt FROM notes WHERE is_trashed = 0 AND deleted_at IS NULL;',
      ).getSingleOrNull();

      final ftsCount = ftsRows?.read<int>('cnt') ?? 0;
      final noteCount = noteRows?.read<int>('cnt') ?? 0;

      if (noteCount > 0 && (ftsCount == 0 || ftsCount < noteCount * 0.8)) {
        debugPrint(
          '[QuietPaper FTS] Index integrity check failed: ftsCount=$ftsCount vs noteCount=$noteCount. Scheduling background rebuild.',
        );
        _needsSearchIndexRebuild = true;
      }
    } catch (e) {
      debugPrint(
        '[QuietPaper FTS] Integrity check error: $e. Scheduling background rebuild.',
      );
      _needsSearchIndexRebuild = true;
    }
  }

  Future<void> _createFts5TablesAndTriggers() async {
    try {
      await customStatement('''
        CREATE VIRTUAL TABLE IF NOT EXISTS note_search_prefix USING fts5(
            note_id UNINDEXED,
            title,
            body_text,
            tags,
            tokenize = 'unicode61 remove_diacritics 2'
        );
      ''');
    } catch (e) {
      debugPrint('[QuietPaper FTS] Error creating note_search_prefix: $e');
    }

    try {
      await customStatement('''
        CREATE VIRTUAL TABLE IF NOT EXISTS note_search_trigram USING fts5(
            note_id UNINDEXED,
            title,
            body_text,
            tags,
            tokenize = 'trigram'
        );
      ''');
    } catch (e) {
      debugPrint('[QuietPaper FTS] Error creating note_search_trigram: $e');
    }

    try {
      await customStatement('''
        CREATE TRIGGER IF NOT EXISTS trg_notes_fts_delete AFTER DELETE ON notes
        BEGIN
          DELETE FROM note_search_prefix WHERE note_id = old.id;
          DELETE FROM note_search_trigram WHERE note_id = old.id;
        END;
      ''');
    } catch (e) {
      debugPrint('[QuietPaper FTS] Error creating trg_notes_fts_delete: $e');
    }
  }

  Future<void> _backfillSearchIndex() async {
    await rebuildSearchIndex(batchSize: 500);
  }

  /// Updates or inserts a note into both FTS5 search indexes atomically.
  Future<void> indexNoteForSearch(String noteId) async {
    try {
      final note = await (select(
        notesTable,
      )..where((n) => n.id.equals(noteId))).getSingleOrNull();
      if (note == null || note.isTrashed || note.deletedAt != null) {
        await removeNoteFromSearchIndex(noteId);
        return;
      }

      final tags = await _getTagsForNote(noteId);
      final tagNames = tags.map((t) => t.name).toList();

      final projection = SearchIndexProjection.project(
        noteId: note.id,
        title: note.title,
        content: note.content,
        tags: tagNames,
        isTrashed: note.isTrashed,
        deletedAt: note.deletedAt,
      );

      await customStatement(
        'DELETE FROM note_search_prefix WHERE note_id = ?;',
        [noteId],
      );
      await customStatement(
        'DELETE FROM note_search_trigram WHERE note_id = ?;',
        [noteId],
      );

      if (projection.title.isNotEmpty ||
          projection.bodyText.isNotEmpty ||
          projection.tags.isNotEmpty) {
        await customStatement(
          'INSERT INTO note_search_prefix (note_id, title, body_text, tags) VALUES (?, ?, ?, ?);',
          [
            projection.noteId,
            projection.title,
            projection.bodyText,
            projection.tags,
          ],
        );
        await customStatement(
          'INSERT INTO note_search_trigram (note_id, title, body_text, tags) VALUES (?, ?, ?, ?);',
          [
            projection.noteId,
            projection.title,
            projection.bodyText,
            projection.tags,
          ],
        );
      }
    } catch (e) {
      debugPrint('[QuietPaper FTS] Error indexing note $noteId: $e');
    }
  }

  /// Removes a note from both FTS5 search indexes.
  Future<void> removeNoteFromSearchIndex(String noteId) async {
    try {
      await customStatement(
        'DELETE FROM note_search_prefix WHERE note_id = ?;',
        [noteId],
      );
      await customStatement(
        'DELETE FROM note_search_trigram WHERE note_id = ?;',
        [noteId],
      );
    } catch (e) {
      debugPrint(
        '[QuietPaper FTS] Error removing note $noteId from search index: $e',
      );
    }
  }

  /// Completely clears and repopulates both FTS search indexes using batched transactions.
  /// Yields execution to the event loop between batches to prevent UI freezes and ANRs on large databases.
  Future<void> rebuildSearchIndex({
    int batchSize = 500,
    void Function(int completed, int total)? onProgress,
  }) async {
    try {
      await transaction(() async {
        await customStatement('DELETE FROM note_search_prefix;');
        await customStatement('DELETE FROM note_search_trigram;');
      });
    } catch (e) {
      debugPrint('[QuietPaper FTS] Error clearing FTS tables: $e');
    }

    final countResult = await customSelect(
      'SELECT COUNT(*) as cnt FROM notes WHERE is_trashed = 0 AND deleted_at IS NULL;',
    ).getSingleOrNull();
    final totalNotes = countResult?.read<int>('cnt') ?? 0;

    if (totalNotes == 0) {
      _needsSearchIndexRebuild = false;
      onProgress?.call(0, 0);
      return;
    }

    int processed = 0;
    int offset = 0;

    while (offset < totalNotes) {
      final batchNotes = await customSelect(
        'SELECT id, title, content, is_trashed, deleted_at FROM notes '
        'WHERE is_trashed = 0 AND deleted_at IS NULL ORDER BY updated_at DESC LIMIT ? OFFSET ?;',
        variables: [Variable.withInt(batchSize), Variable.withInt(offset)],
      ).get();

      if (batchNotes.isEmpty) break;

      final batchIds = batchNotes.map((n) => n.read<String>('id')).toList();
      final tagsMap = await getTagsForNoteIds(batchIds);

      try {
        await transaction(() async {
          for (final row in batchNotes) {
            final noteId = row.read<String>('id');
            final title = row.read<String>('title');
            final content = row.read<String>('content');
            final isTrashed = row.read<bool>('is_trashed');
            final deletedAt = row.read<DateTime?>('deleted_at');
            final tags = (tagsMap[noteId] ?? []).map((t) => t.name).toList();

            final projection = SearchIndexProjection.project(
              noteId: noteId,
              title: title,
              content: content,
              tags: tags,
              isTrashed: isTrashed,
              deletedAt: deletedAt,
            );

            if (projection.title.isNotEmpty ||
                projection.bodyText.isNotEmpty ||
                projection.tags.isNotEmpty) {
              await customStatement(
                'INSERT INTO note_search_prefix (note_id, title, body_text, tags) VALUES (?, ?, ?, ?);',
                [
                  projection.noteId,
                  projection.title,
                  projection.bodyText,
                  projection.tags,
                ],
              );
              await customStatement(
                'INSERT INTO note_search_trigram (note_id, title, body_text, tags) VALUES (?, ?, ?, ?);',
                [
                  projection.noteId,
                  projection.title,
                  projection.bodyText,
                  projection.tags,
                ],
              );
            }
          }
        });
      } catch (e) {
        debugPrint('[QuietPaper FTS] Error inserting batch into FTS: $e');
      }

      processed += batchNotes.length;
      offset += batchSize;
      onProgress?.call(processed, totalNotes);

      // Yield to event loop between batches — prevents ANR and allows UI/GC to run smoothly
      await Future.delayed(const Duration(milliseconds: 5));
    }

    _needsSearchIndexRebuild = false;
  }

  /// Tier 1 candidate retrieval: queries prefix and trigram FTS5 indexes and merges candidate note IDs.
  Future<List<String>> searchNoteCandidateIds(
    CompiledSearchQuery query, {
    int limit = 200,
  }) async {
    if (query.isEmpty) return const [];

    final candidateIds = <String>{};

    // 1. Prefix query in note_search_prefix
    if (query.ftsPrefixExpression.isNotEmpty) {
      try {
        final rows = await customSelect(
          'SELECT note_id FROM note_search_prefix WHERE note_search_prefix MATCH ? ORDER BY rank LIMIT ?;',
          variables: [
            Variable.withString(query.ftsPrefixExpression),
            Variable.withInt(limit),
          ],
        ).get();
        for (final row in rows) {
          final id = row.read<String>('note_id');
          candidateIds.add(id);
        }
      } catch (e) {
        debugPrint('[QuietPaper FTS] Error querying prefix FTS: $e');
      }
    }

    // 2. Trigram query in note_search_trigram (for substring matches like 'part' in 'counterpart')
    if (query.isTrigramEligible &&
        query.ftsTrigramExpression.isNotEmpty &&
        candidateIds.length < limit) {
      try {
        final trigramLimit = limit - candidateIds.length;
        final rows = await customSelect(
          'SELECT note_id FROM note_search_trigram WHERE note_search_trigram MATCH ? ORDER BY rank LIMIT ?;',
          variables: [
            Variable.withString(query.ftsTrigramExpression),
            Variable.withInt(trigramLimit),
          ],
        ).get();
        for (final row in rows) {
          final id = row.read<String>('note_id');
          candidateIds.add(id);
        }
      } catch (e) {
        debugPrint('[QuietPaper FTS] Error querying trigram FTS: $e');
      }
    }

    // 3. Fallback for very short queries (1-2 chars) or if FTS returns zero results
    if (candidateIds.isEmpty && query.cleanQuery.isNotEmpty) {
      try {
        final pattern = '%${query.cleanQuery}%';
        final rows = await customSelect(
          'SELECT id FROM notes WHERE is_trashed = 0 AND deleted_at IS NULL AND (LOWER(title) LIKE ? OR LOWER(content) LIKE ?) LIMIT ?;',
          variables: [
            Variable.withString(pattern),
            Variable.withString(pattern),
            Variable.withInt(limit),
          ],
        ).get();
        for (final row in rows) {
          candidateIds.add(row.read<String>('id'));
        }
      } catch (e) {
        debugPrint('[QuietPaper FTS] Error querying LIKE fallback: $e');
      }
    }

    return candidateIds.toList();
  }

  /// Fetches lightweight SearchCandidateDto records (omitting heavy body content)
  /// for instant Phase 1 title and tag matching without memory overhead.
  Future<List<SearchCandidateDto>> getSearchCandidatesLightweight(
    List<String> noteIds,
  ) async {
    if (noteIds.isEmpty) return const [];

    final rows = await (select(
      notesTable,
    )..where((n) => n.id.isIn(noteIds) & n.isTrashed.equals(false))).get();

    if (rows.isEmpty) return const [];

    final actualIds = rows.map((n) => n.id).toList();
    final tagsMap = await getTagsForNoteIds(actualIds);

    return rows.map((n) {
      final tags = (tagsMap[n.id] ?? []).map((t) => t.name).toList();
      return SearchCandidateDto(
        id: n.id,
        title: n.title,
        content:
            '', // Intentionally omitted for Phase 1 instant title/tag matching
        tags: tags,
        updatedAt: n.updatedAt,
        isPinned: n.isPinned,
        isArchived: n.isArchived,
        isPasswordProtected: false,
      );
    }).toList();
  }

  /// Fetches minimal SearchCandidateDto records for candidate IDs in memory-safe chunks of 50
  /// and truncates extremely large notes to prevent heap exhaustion across isolate boundaries.
  Future<List<SearchCandidateDto>> getSearchCandidatesByIds(
    List<String> noteIds,
  ) async {
    if (noteIds.isEmpty) return const [];

    final results = <SearchCandidateDto>[];
    const batchSize = 50;

    for (var i = 0; i < noteIds.length; i += batchSize) {
      final batchIds = noteIds.sublist(
        i,
        (i + batchSize < noteIds.length) ? i + batchSize : noteIds.length,
      );
      final rows = await (select(
        notesTable,
      )..where((n) => n.id.isIn(batchIds) & n.isTrashed.equals(false))).get();

      if (rows.isEmpty) continue;

      final actualIds = rows.map((n) => n.id).toList();
      final tagsMap = await getTagsForNoteIds(actualIds);

      for (final n in rows) {
        final tags = (tagsMap[n.id] ?? []).map((t) => t.name).toList();
        // Defensive cap: truncate excessively large notes to 50,000 characters to prevent isolate memory exhaustion
        final content = n.content.length > 50000
            ? n.content.substring(0, 50000)
            : n.content;
        results.add(
          SearchCandidateDto(
            id: n.id,
            title: n.title,
            content: content,
            tags: tags,
            updatedAt: n.updatedAt,
            isPinned: n.isPinned,
            isArchived: n.isArchived,
            isPasswordProtected: SearchIndexProjection.isPasswordProtected(
              n.content,
            ),
          ),
        );
      }
    }

    return results;
  }

  // ==========================================
  // NOTE OPERATIONS & STREAM QUERIES
  // ==========================================

  /// Watches notes filtered by lifecycle state (active, archived, or trashed), optional tag, and optional search query.
  Stream<List<NoteWithTags>> watchNotes({
    bool isArchived = false,
    bool isTrashed = false,
    bool? isPinned,
    String? filterTag,
    String? searchQuery,
    List<String>? matchingNoteIds,
  }) {
    final notesQuery = select(notesTable);

    notesQuery.where(
      (n) => n.isArchived.equals(isArchived) & n.isTrashed.equals(isTrashed),
    );

    if (isPinned != null) {
      if (isPinned) {
        final tagPinnedSub = selectOnly(noteTagsTable)
          ..addColumns([noteTagsTable.noteId])
          ..where(
            noteTagsTable.noteId.equalsExp(notesTable.id) &
                noteTagsTable.isPinned.equals(true),
          );
        notesQuery.where(
          (n) => n.isPinned.equals(true) | existsQuery(tagPinnedSub),
        );
      } else {
        notesQuery.where((n) => n.isPinned.equals(false));
      }
    }

    if (filterTag != null && filterTag.trim().isNotEmpty) {
      final normalizedTag = TagParser.normalizeTag(filterTag);
      notesQuery.where((n) {
        final subQuery = selectOnly(noteTagsTable)
          ..join([
            innerJoin(tagsTable, tagsTable.id.equalsExp(noteTagsTable.tagId)),
          ])
          ..addColumns([noteTagsTable.noteId])
          ..where(
            tagNameMatchesSubtree(tagsTable.name, normalizedTag) &
                noteTagsTable.noteId.equalsExp(n.id),
          );
        return existsQuery(subQuery);
      });
    }

    if (searchQuery != null && searchQuery.trim().isNotEmpty) {
      final pattern = '%${searchQuery.trim().toLowerCase()}%';
      final tagMatch = TagParser.normalizeTag(searchQuery.trim());

      notesQuery.where((n) {
        final titleOrContentMatch =
            n.title.lower().like(pattern) | n.content.lower().like(pattern);

        final tagSubQuery = selectOnly(noteTagsTable)
          ..join([
            innerJoin(tagsTable, tagsTable.id.equalsExp(noteTagsTable.tagId)),
          ])
          ..addColumns([noteTagsTable.noteId])
          ..where(
            tagsTable.name.lower().like('%$tagMatch%') &
                noteTagsTable.noteId.equalsExp(n.id),
          );

        final docSubQuery = selectOnly(documentsTable)
          ..addColumns([documentsTable.noteId])
          ..where(
            documentsTable.noteId.equalsExp(n.id) &
                documentsTable.isDeleted.equals(false) &
                documentsTable.title.lower().like(pattern),
          );

        final matchesAdditional =
            (matchingNoteIds != null && matchingNoteIds.isNotEmpty)
            ? n.id.isIn(matchingNoteIds)
            : const Constant(false);

        return titleOrContentMatch |
            existsQuery(tagSubQuery) |
            existsQuery(docSubQuery) |
            matchesAdditional;
      });
    }

    if (isTrashed) {
      notesQuery.orderBy([
        (n) => OrderingTerm(expression: n.deletedAt, mode: OrderingMode.desc),
        (n) => OrderingTerm(expression: n.updatedAt, mode: OrderingMode.desc),
      ]);
    } else if (isArchived) {
      notesQuery.orderBy([
        (n) => OrderingTerm(expression: n.updatedAt, mode: OrderingMode.desc),
      ]);
    } else {
      notesQuery.orderBy([
        (n) => OrderingTerm(expression: n.isPinned, mode: OrderingMode.desc),
        (n) => OrderingTerm(expression: n.updatedAt, mode: OrderingMode.desc),
      ]);
    }

    return notesQuery.watch().asyncMap((notesList) async {
      if (notesList.isEmpty) return [];

      final noteIds = notesList.map((n) => n.id).toList();
      final tagsByNoteId = await getTagsForNoteIds(noteIds);

      return notesList.map((note) {
        return NoteWithTags(note: note, tags: tagsByNoteId[note.id] ?? []);
      }).toList();
    });
  }

  /// Get single note by ID with tags
  Future<NoteWithTags?> getNoteWithTags(String noteId) async {
    final note = await (select(
      notesTable,
    )..where((n) => n.id.equals(noteId))).getSingleOrNull();
    if (note == null) return null;

    final tags = await _getTagsForNote(noteId);
    return NoteWithTags(note: note, tags: tags);
  }

  /// Watch single note by ID with tags
  Stream<NoteWithTags?> watchNoteWithTags(String noteId) {
    return (select(notesTable)..where((n) => n.id.equals(noteId)))
        .watchSingleOrNull()
        .asyncMap((note) async {
          if (note == null) return null;
          final tags = await _getTagsForNote(noteId);
          return NoteWithTags(note: note, tags: tags);
        });
  }

  /// Get single journal entry by normalized calendar date string (YYYY-MM-DD)
  Future<NoteWithTags?> getJournalEntry(String journalDate) async {
    final note = await (select(
      notesTable,
    )..where((n) => n.journalDate.equals(journalDate))).getSingleOrNull();
    if (note == null) return null;

    final tags = await _getTagsForNote(note.id);
    return NoteWithTags(note: note, tags: tags);
  }

  /// Watch single journal entry by normalized calendar date string (YYYY-MM-DD)
  Stream<NoteWithTags?> watchJournalEntry(String journalDate) {
    return (select(notesTable)..where((n) => n.journalDate.equals(journalDate)))
        .watchSingleOrNull()
        .asyncMap((note) async {
          if (note == null) return null;
          final tags = await _getTagsForNote(note.id);
          return NoteWithTags(note: note, tags: tags);
        });
  }

  /// Fetches historical journal entries for On This Day (matching month and day, strictly before year, non-trashed)
  Future<List<NoteWithTags>> getOnThisDayEntries({
    required int month,
    required int day,
    required int beforeYear,
  }) async {
    final monthStr = month.toString().padLeft(2, '0');
    final dayStr = day.toString().padLeft(2, '0');
    final suffix = '-$monthStr-$dayStr';

    final query = select(notesTable)
      ..where(
        (n) =>
            n.journalDate.isNotNull() &
            n.isTrashed.equals(false) &
            n.journalDate.like('%$suffix'),
      )
      ..orderBy([(n) => OrderingTerm.desc(n.journalDate)]);

    final rawNotes = await query.get();
    final validNotes = rawNotes.where((n) {
      final dateStr = n.journalDate;
      if (dateStr == null) return false;
      final parts = dateStr.split('-');
      if (parts.length != 3) return false;
      final y = int.tryParse(parts[0]);
      return y != null && y < beforeYear;
    }).toList();

    if (validNotes.isEmpty) return const [];
    final ids = validNotes.map((n) => n.id).toList();
    final tagsMap = await getTagsForNoteIds(ids);

    return validNotes
        .map((n) => NoteWithTags(note: n, tags: tagsMap[n.id] ?? []))
        .toList();
  }

  /// Watches historical journal entries for On This Day
  Stream<List<NoteWithTags>> watchOnThisDayEntries({
    required int month,
    required int day,
    required int beforeYear,
  }) {
    final monthStr = month.toString().padLeft(2, '0');
    final dayStr = day.toString().padLeft(2, '0');
    final suffix = '-$monthStr-$dayStr';

    final query = select(notesTable)
      ..where(
        (n) =>
            n.journalDate.isNotNull() &
            n.isTrashed.equals(false) &
            n.journalDate.like('%$suffix'),
      )
      ..orderBy([(n) => OrderingTerm.desc(n.journalDate)]);

    return query.watch().asyncMap((rawNotes) async {
      final validNotes = rawNotes.where((n) {
        final dateStr = n.journalDate;
        if (dateStr == null) return false;
        final parts = dateStr.split('-');
        if (parts.length != 3) return false;
        final y = int.tryParse(parts[0]);
        return y != null && y < beforeYear;
      }).toList();

      if (validNotes.isEmpty) return <NoteWithTags>[];
      final ids = validNotes.map((n) => n.id).toList();
      final tagsMap = await getTagsForNoteIds(ids);

      return validNotes
          .map((n) => NoteWithTags(note: n, tags: tagsMap[n.id] ?? []))
          .toList();
    });
  }

  /// Watches active historical journal entries matching any of the specified [dateStrings] (YYYY-MM-DD)
  Stream<List<NoteWithTags>> watchNotesForDates(List<String> dateStrings) {
    if (dateStrings.isEmpty) {
      return Stream.value(<NoteWithTags>[]);
    }

    final query = select(notesTable)
      ..where(
        (n) =>
            n.journalDate.isNotNull() &
            n.isTrashed.equals(false) &
            n.journalDate.isIn(dateStrings),
      )
      ..orderBy([
        (n) => OrderingTerm.desc(n.journalDate),
        (n) => OrderingTerm.desc(n.createdAt),
      ]);

    return query.watch().asyncMap((rawNotes) async {
      if (rawNotes.isEmpty) return <NoteWithTags>[];
      final ids = rawNotes.map((n) => n.id).toList();
      final tagsMap = await getTagsForNoteIds(ids);

      return rawNotes
          .map((n) => NoteWithTags(note: n, tags: tagsMap[n.id] ?? []))
          .toList();
    });
  }

  /// Returns the earliest calendar year of active journal entries in the database,
  /// or null if no active journal entries exist.
  /// Watches the oldest active journal day, including backfill, sync and Trash changes.
  Stream<int?> watchEarliestJournalYear() {
    final query = select(notesTable)
      ..where((n) => n.journalDate.isNotNull() & n.isTrashed.equals(false))
      ..orderBy([(n) => OrderingTerm.asc(n.journalDate)])
      ..limit(1);
    return query.watchSingleOrNull().map((first) {
      final date = first?.journalDate;
      return date == null ? null : int.tryParse(date.split('-').first);
    }).distinct();
  }

  Future<int?> getEarliestJournalYear() async {
    final query = select(notesTable)
      ..where((n) => n.journalDate.isNotNull() & n.isTrashed.equals(false))
      ..orderBy([(n) => OrderingTerm.asc(n.journalDate)])
      ..limit(1);

    final first = await query.getSingleOrNull();
    if (first == null || first.journalDate == null) return null;
    final parts = first.journalDate!.split('-');
    if (parts.isEmpty) return null;
    return int.tryParse(parts[0]);
  }

  /// Retrieves the set of calendar date strings (YYYY-MM-DD) that have active journal entries for a given month
  Future<Set<String>> getJournalDatesForMonth(int year, int month) async {
    final yStr = year.toString().padLeft(4, '0');
    final mStr = month.toString().padLeft(2, '0');
    final prefix = '$yStr-$mStr-';

    final query = selectOnly(notesTable)
      ..addColumns([notesTable.journalDate])
      ..where(
        notesTable.journalDate.isNotNull() &
            notesTable.isTrashed.equals(false) &
            notesTable.journalDate.like('$prefix%'),
      );

    final rows = await query.get();
    return rows.map((r) => r.read(notesTable.journalDate)!).toSet();
  }

  /// Watches the set of calendar date strings (YYYY-MM-DD) that have active journal entries for a given month
  Stream<Set<String>> watchJournalDatesForMonth(int year, int month) {
    final yStr = year.toString().padLeft(4, '0');
    final mStr = month.toString().padLeft(2, '0');
    final prefix = '$yStr-$mStr-';

    final query = selectOnly(notesTable)
      ..addColumns([notesTable.journalDate])
      ..where(
        notesTable.journalDate.isNotNull() &
            notesTable.isTrashed.equals(false) &
            notesTable.journalDate.like('$prefix%'),
      );

    return query.watch().map(
      (rows) => rows.map((r) => r.read(notesTable.journalDate)!).toSet(),
    );
  }

  /// Retrieves all active journal entries ordered chronologically (newest date first)
  Future<List<NoteWithTags>> getAllJournalEntries() async {
    final query = select(notesTable)
      ..where((n) => n.journalDate.isNotNull() & n.isTrashed.equals(false))
      ..orderBy([(n) => OrderingTerm.desc(n.journalDate)]);

    final rawNotes = await query.get();
    if (rawNotes.isEmpty) return const [];
    final ids = rawNotes.map((n) => n.id).toList();
    final tagsMap = await getTagsForNoteIds(ids);

    return rawNotes
        .map((n) => NoteWithTags(note: n, tags: tagsMap[n.id] ?? []))
        .toList();
  }

  /// Watches all active journal entries ordered chronologically (newest date first)
  Stream<List<NoteWithTags>> watchAllJournalEntries() {
    final query = select(notesTable)
      ..where((n) => n.journalDate.isNotNull() & n.isTrashed.equals(false))
      ..orderBy([(n) => OrderingTerm.desc(n.journalDate)]);

    return query.watch().asyncMap((rawNotes) async {
      if (rawNotes.isEmpty) return <NoteWithTags>[];
      final ids = rawNotes.map((n) => n.id).toList();
      final tagsMap = await getTagsForNoteIds(ids);

      return rawNotes
          .map((n) => NoteWithTags(note: n, tags: tagsMap[n.id] ?? []))
          .toList();
    });
  }

  /// Internal consistency check utility to detect any duplicate journal dates
  Future<List<String>> validateJournalIntegrity() async {
    try {
      final rows = await customSelect(
        'SELECT journal_date, COUNT(*) as cnt FROM notes WHERE journal_date IS NOT NULL GROUP BY journal_date HAVING cnt > 1;',
      ).get();
      return rows.map((r) => r.read<String>('journal_date')).toList();
    } catch (_) {
      return const [];
    }
  }

  /// Create or update a note and sync tags
  Future<void> saveNote({
    required String id,
    required String title,
    required String content,
    required DateTime createdAt,
    required DateTime updatedAt,
    required bool isPinned,
    bool isArchived = false,
    bool isTrashed = false,
    DateTime? deletedAt,
    List<String>? tags,
    List<String>? pinnedTags,
    List<NoteImportSource>? importSources,
    String? journalDate,
    int? serverRevision,
    bool isDirty = true,
    DateTime? syncedAt,
    bool preserveEmptyTags = false,
  }) async {
    final effectiveJournalDate =
        journalDate ??
        JournalMetadataService.extractJournalMetadata(content).journalDate;

    await transaction(() async {
      final priorSourceRow = await (select(
        notesTable,
      )..where((n) => n.id.equals(id))).getSingleOrNull();
      final sources = NoteImportSource.union([
        ...NoteImportSource.decode(priorSourceRow?.importSources),
        ...?importSources,
      ]);
      final encodedSources = jsonEncode(
        sources.map((s) => s.toJson()).toList(),
      );
      final incomingSources = jsonEncode(
        NoteImportSource.union(
          importSources ?? [],
        ).map((s) => s.toJson()).toList(),
      );
      final effectiveDirty =
          isDirty ||
          (importSources != null && encodedSources != incomingSources);
      // Resolve the note's current tag set first so per-tag pins can be pruned
      // to tags the note still carries.
      final extractedTags = (preserveEmptyTags && tags != null)
          ? tags
          : ((tags != null && tags.isNotEmpty)
                ? tags
                : TagParser.extractTags('$title\n$content'));
      final normalizedTagSet = extractedTags
          .map(TagParser.normalizeTag)
          .where(TagParser.isValidTag)
          .toSet();

      // Per-tag pin set: from sync (explicit [pinnedTags]) or, for local edits,
      // preserved from the existing row. Always intersected with current tags.
      final List<String> pinnedSource;
      if (pinnedTags != null) {
        pinnedSource = pinnedTags;
      } else {
        final existing = await (select(
          notesTable,
        )..where((n) => n.id.equals(id))).getSingleOrNull();
        pinnedSource = _decodePinnedTags(existing?.pinnedTags);
      }
      final effectivePinned = pinnedSource
          .map(TagParser.normalizeTag)
          .where(TagParser.isValidTag)
          .where(normalizedTagSet.contains)
          .toSet();

      await into(notesTable).insertOnConflictUpdate(
        NotesTableCompanion.insert(
          id: id,
          title: Value(title),
          content: Value(content),
          createdAt: createdAt,
          updatedAt: updatedAt,
          isPinned: Value(isPinned),
          isArchived: Value(isArchived),
          isTrashed: Value(isTrashed),
          deletedAt: Value(deletedAt),
          serverRevision: Value(serverRevision ?? priorSourceRow?.serverRevision ?? 0),
          isDirty: Value(effectiveDirty),
          syncedAt: Value(syncedAt),
          journalDate: Value(effectiveJournalDate),
          pinnedTags: Value(_encodePinnedTags(effectivePinned)),
          importSources: Value(
            jsonEncode(sources.map((s) => s.toJson()).toList()),
          ),
        ),
      );

      await _indexImportSources(id, sources);
      await _syncNoteTags(
        id,
        extractedTags,
        pinnedNames: effectivePinned,
        isSyncIngestion: !isDirty,
      );

      // Atomic FTS5 Search Index Maintenance
      await customStatement(
        'DELETE FROM note_search_prefix WHERE note_id = ?;',
        [id],
      );
      await customStatement(
        'DELETE FROM note_search_trigram WHERE note_id = ?;',
        [id],
      );

      if (!isTrashed && deletedAt == null) {
        final projection = SearchIndexProjection.project(
          noteId: id,
          title: title,
          content: content,
          tags: extractedTags,
          isTrashed: isTrashed,
          deletedAt: deletedAt,
        );

        if (projection.title.isNotEmpty ||
            projection.bodyText.isNotEmpty ||
            projection.tags.isNotEmpty) {
          await customStatement(
            'INSERT INTO note_search_prefix (note_id, title, body_text, tags) VALUES (?, ?, ?, ?);',
            [
              projection.noteId,
              projection.title,
              projection.bodyText,
              projection.tags,
            ],
          );
          await customStatement(
            'INSERT INTO note_search_trigram (note_id, title, body_text, tags) VALUES (?, ?, ?, ?);',
            [
              projection.noteId,
              projection.title,
              projection.bodyText,
              projection.tags,
            ],
          );
        }
      }

      await indexNoteTasks(
        id,
        content,
        eligible: !isArchived && !isTrashed && deletedAt == null,
      );

      // Sync derived note links
      await _syncNoteLinks(id, content);
    });
  }

  /// Set or clear the local share bookkeeping (share slug + public URL) for a note.
  /// These columns are local-only (not synced); pass null to clear on unshare.
  Future<void> setNoteShareInfo(
    String noteId, {
    String? shareId,
    String? shareUrl,
  }) async {
    await (update(notesTable)..where((n) => n.id.equals(noteId))).write(
      NotesTableCompanion(shareId: Value(shareId), shareUrl: Value(shareUrl)),
    );
  }

  /// Toggle or set the GLOBAL pin status (pinned everywhere: All Notes, the
  /// Pinned view, and inside every tag the note belongs to).
  Future<void> setPinned(String noteId, bool isPinned) async {
    await (update(notesTable)..where((n) => n.id.equals(noteId))).write(
      NotesTableCompanion(
        isPinned: Value(isPinned),
        isDirty: const Value(true),
      ),
    );
  }

  /// Encode a set of normalized tag names to the JSON stored in
  /// `notes.pinned_tags`. Empty collapses to null to keep the column tidy.
  static String? _encodePinnedTags(Iterable<String> names) {
    final list = names.toList();
    if (list.isEmpty) return null;
    return jsonEncode(list);
  }

  /// Decode `notes.pinned_tags` into a list of normalized tag names.
  static List<String> _decodePinnedTags(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.map((e) => e.toString()).toList();
      }
    } catch (_) {}
    return const [];
  }

  /// Set or clear a per-tag ("local") pin: whether [noteId] is pinned within the
  /// tag named [tagName]. Updates the authoritative `notes.pinned_tags` set and
  /// the denormalized `note_tags.is_pinned` cache, and marks the note dirty so
  /// the change rides out inside the encrypted note content on next sync.
  Future<void> setPinnedInTag(
    String noteId,
    String tagName,
    bool pinned,
  ) async {
    final norm = TagParser.normalizeTag(tagName);
    if (!TagParser.isValidTag(norm)) return;

    await transaction(() async {
      final note = await (select(
        notesTable,
      )..where((n) => n.id.equals(noteId))).getSingleOrNull();
      if (note == null) return;

      final current = _decodePinnedTags(note.pinnedTags).toSet();
      if (pinned) {
        current.add(norm);
      } else {
        current.remove(norm);
      }

      await (update(notesTable)..where((n) => n.id.equals(noteId))).write(
        NotesTableCompanion(
          pinnedTags: Value(_encodePinnedTags(current)),
          isDirty: const Value(true),
        ),
      );

      final tag = await (select(
        tagsTable,
      )..where((t) => t.name.equals(norm))).getSingleOrNull();
      if (tag != null) {
        await (update(noteTagsTable)..where(
              (nt) => nt.noteId.equals(noteId) & nt.tagId.equals(tag.id),
            ))
            .write(NoteTagsTableCompanion(isPinned: Value(pinned)));
      }
    });
  }

  /// Archive note: archived = true, trashed = false
  Future<void> archiveNote(String noteId) async {
    await (update(notesTable)..where((n) => n.id.equals(noteId))).write(
      NotesTableCompanion(
        isArchived: const Value(true),
        isTrashed: const Value(false),
        deletedAt: const Value(null),
        isDirty: const Value(true),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  /// Unarchive note: archived = false, trashed = false
  Future<void> unarchiveNote(String noteId) async {
    await (update(notesTable)..where((n) => n.id.equals(noteId))).write(
      NotesTableCompanion(
        isArchived: const Value(false),
        isTrashed: const Value(false),
        deletedAt: const Value(null),
        isDirty: const Value(true),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  /// Move note to Trash: trashed = true, archived = false, records deletedAt
  Future<void> trashNote(String noteId) async {
    await transaction(() async {
      await (update(notesTable)..where((n) => n.id.equals(noteId))).write(
        NotesTableCompanion(
          isTrashed: const Value(true),
          isArchived: const Value(false),
          deletedAt: Value(DateTime.now()),
          isDirty: const Value(true),
          updatedAt: Value(DateTime.now()),
        ),
      );
      await removeNoteFromSearchIndex(noteId);
    });
  }

  /// Restore note from Trash: trashed = false, archived = false, deletedAt = null
  ///
  /// When [restoreUpdatedAt] is provided (e.g. undoing a trash action), the
  /// note's modification date is reset to that value so the round-trip leaves
  /// the modification date untouched. Otherwise it defaults to now.
  Future<void> restoreFromTrash(
    String noteId, {
    DateTime? restoreUpdatedAt,
  }) async {
    await transaction(() async {
      await (update(notesTable)..where((n) => n.id.equals(noteId))).write(
        NotesTableCompanion(
          isTrashed: const Value(false),
          isArchived: const Value(false),
          deletedAt: const Value(null),
          isDirty: const Value(true),
          updatedAt: Value(restoreUpdatedAt ?? DateTime.now()),
        ),
      );
      await indexNoteForSearch(noteId);
    });
  }

  /// Permanent hard deletion of a single note
  Future<void> deletePermanently(
    String noteId, {
    bool enqueueSync = true,
  }) async {
    await transaction(() async {
      await (delete(noteLinksTable)..where(
            (nl) =>
                nl.sourceNoteId.equals(noteId) | nl.targetNoteId.equals(noteId),
          ))
          .go();
      await (delete(
        noteVersionsTable,
      )..where((v) => v.noteId.equals(noteId))).go();
      await (delete(
        noteTagsTable,
      )..where((nt) => nt.noteId.equals(noteId))).go();
      await (delete(notesTable)..where((n) => n.id.equals(noteId))).go();
      await removeNoteFromSearchIndex(noteId);
      await _cleanupOrphanedTags();
      // Record permanent delete in sync queue so server registers deletion
      if (enqueueSync) {
        await enqueueSyncOperation(noteId, 'delete');
      }
    });
  }

  /// Empty all notes currently in Trash
  Future<void> emptyTrash({bool enqueueSync = true}) async {
    await transaction(() async {
      final trashedNotes = await (select(
        notesTable,
      )..where((n) => n.isTrashed.equals(true))).get();
      final trashedIds = trashedNotes.map((n) => n.id).toList();

      if (trashedIds.isNotEmpty) {
        for (final id in trashedIds) {
          await removeNoteFromSearchIndex(id);
        }
        await (delete(noteLinksTable)..where(
              (nl) =>
                  nl.sourceNoteId.isIn(trashedIds) |
                  nl.targetNoteId.isIn(trashedIds),
            ))
            .go();
        await (delete(
          noteVersionsTable,
        )..where((v) => v.noteId.isIn(trashedIds))).go();
        await (delete(
          noteTagsTable,
        )..where((nt) => nt.noteId.isIn(trashedIds))).go();
        await (delete(notesTable)..where((n) => n.id.isIn(trashedIds))).go();
        await _cleanupOrphanedTags();
        if (enqueueSync) {
          for (final id in trashedIds) {
            await enqueueSyncOperation(id, 'delete');
          }
        }
      }
    });
  }

  /// Batch archive
  Future<void> archiveNotes(List<String> noteIds) async {
    if (noteIds.isEmpty) return;
    await (update(notesTable)..where((n) => n.id.isIn(noteIds))).write(
      NotesTableCompanion(
        isArchived: const Value(true),
        isTrashed: const Value(false),
        deletedAt: const Value(null),
        isDirty: const Value(true),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  /// Batch unarchive
  Future<void> unarchiveNotes(List<String> noteIds) async {
    if (noteIds.isEmpty) return;
    await (update(notesTable)..where((n) => n.id.isIn(noteIds))).write(
      NotesTableCompanion(
        isArchived: const Value(false),
        isTrashed: const Value(false),
        deletedAt: const Value(null),
        isDirty: const Value(true),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  /// Batch trash
  Future<void> trashNotes(List<String> noteIds) async {
    if (noteIds.isEmpty) return;
    await transaction(() async {
      await (update(notesTable)..where((n) => n.id.isIn(noteIds))).write(
        NotesTableCompanion(
          isTrashed: const Value(true),
          isArchived: const Value(false),
          deletedAt: Value(DateTime.now()),
          isDirty: const Value(true),
          updatedAt: Value(DateTime.now()),
        ),
      );
      for (final id in noteIds) {
        await removeNoteFromSearchIndex(id);
      }
    });
  }

  /// Batch restore
  Future<void> restoreNotes(List<String> noteIds) async {
    if (noteIds.isEmpty) return;
    await transaction(() async {
      await (update(notesTable)..where((n) => n.id.isIn(noteIds))).write(
        NotesTableCompanion(
          isTrashed: const Value(false),
          isArchived: const Value(false),
          deletedAt: const Value(null),
          isDirty: const Value(true),
          updatedAt: Value(DateTime.now()),
        ),
      );
      for (final id in noteIds) {
        await indexNoteForSearch(id);
      }
    });
  }

  /// Batch permanent deletion
  Future<void> deletePermanentlyBatch(
    List<String> noteIds, {
    bool enqueueSync = true,
  }) async {
    if (noteIds.isEmpty) return;
    await transaction(() async {
      for (final id in noteIds) {
        await removeNoteFromSearchIndex(id);
      }
      await (delete(noteLinksTable)..where(
            (nl) =>
                nl.sourceNoteId.isIn(noteIds) | nl.targetNoteId.isIn(noteIds),
          ))
          .go();
      await (delete(
        noteVersionsTable,
      )..where((v) => v.noteId.isIn(noteIds))).go();
      await (delete(
        noteTagsTable,
      )..where((nt) => nt.noteId.isIn(noteIds))).go();
      await (delete(notesTable)..where((n) => n.id.isIn(noteIds))).go();
      await _cleanupOrphanedTags();
      if (enqueueSync) {
        for (final id in noteIds) {
          await enqueueSyncOperation(id, 'delete');
        }
      }
    });
  }

  /// Legacy helper for deleting a note
  Future<void> deleteNote(String noteId, {bool enqueueSync = true}) async {
    await deletePermanently(noteId, enqueueSync: enqueueSync);
  }

  Future<List<NoteEntity>> getAllNotesRaw() async => select(notesTable).get();

  /// Returns only notes that contain asset/attachment reference schemes in their content.
  Future<List<NoteEntity>> getNotesWithAssetReferences() async =>
      (select(notesTable)..where((t) => t.content.like('%qp://%'))).get();

  /// Returns a lightweight mapping of Note ID to Note Title without reading or
  /// deserializing large note content bodies.
  Future<Map<String, String>> getNoteTitlesMap() async {
    final rows = await (selectOnly(
      notesTable,
    )..addColumns([notesTable.id, notesTable.title])).get();
    return {
      for (final r in rows)
        r.read(notesTable.id)!: r.read(notesTable.title) ?? '',
    };
  }

  /// Calculates storage breakdown by resource category directly from SQLite
  /// using lightweight projected columns instead of hydrating all class entities.
  Future<StorageBreakdown> getStorageBreakdownMetrics() async {
    final attRows =
        await (selectOnly(attachmentsTable)
              ..addColumns([
                attachmentsTable.kind,
                attachmentsTable.mimeType,
                attachmentsTable.byteSize,
              ])
              ..where(attachmentsTable.isDeleted.equals(false)))
            .get();

    final docRows =
        await (selectOnly(documentsTable)
              ..addColumns([documentsTable.byteSize])
              ..where(documentsTable.isDeleted.equals(false)))
            .get();

    var imgBytes = 0;
    var imgCount = 0;
    var docBytes = 0;
    var docCount = 0;
    var otherBytes = 0;
    var otherCount = 0;

    for (final r in attRows) {
      final k = (r.read(attachmentsTable.kind) ?? '').toLowerCase();
      final m = (r.read(attachmentsTable.mimeType) ?? '').toLowerCase();
      final size = r.read(attachmentsTable.byteSize) ?? 0;
      if (k == 'image' || m.startsWith('image/')) {
        imgCount++;
        imgBytes += size;
      } else if (k == 'document' || m == 'application/pdf') {
        docCount++;
        docBytes += size;
      } else {
        otherCount++;
        otherBytes += size;
      }
    }

    for (final r in docRows) {
      final size = r.read(documentsTable.byteSize) ?? 0;
      docCount++;
      docBytes += size;
    }

    return StorageBreakdown(
      imageBytes: imgBytes,
      imageCount: imgCount,
      documentBytes: docBytes,
      documentCount: docCount,
      otherBytes: otherBytes,
      otherCount: otherCount,
    );
  }

  Future<List<AttachmentEntity>> getAllAttachmentsRaw() async =>
      select(attachmentsTable).get();
  Future<List<DocumentEntity>> getAllDocumentsRaw() async =>
      select(documentsTable).get();
  Future<void> deleteAttachmentLocal(String id) async =>
      (delete(attachmentsTable)..where((t) => t.id.equals(id))).go();
  Future<void> deleteDocumentLocal(String id) async =>
      (delete(documentsTable)..where((t) => t.id.equals(id))).go();

  /// Deletes all stored variant rows for an attachment.
  Future<void> deleteAttachmentVariants(String attachmentId) async => (delete(
    attachmentVariantsTable,
  )..where((t) => t.attachmentId.equals(attachmentId))).go();

  /// Removes pending sync-queue entries for a specific entity ID.
  ///
  /// Attachment/document tombstones are enqueued in the generic `noteId`
  /// column so purging a local record does not leave a dangling delete job.
  Future<void> removeSyncQueueEntriesForEntity(String entityId) async =>
      (delete(syncQueueTable)..where((t) => t.noteId.equals(entityId))).go();

  // ==========================================
  // SYNC OPERATIONS & QUERIES
  // ==========================================

  /// Get all local notes marked dirty for pushing
  Future<List<NoteWithTags>> getDirtyNotes() async {
    final dirtyEntities = await (select(
      notesTable,
    )..where((n) => n.isDirty.equals(true))).get();
    if (dirtyEntities.isEmpty) return [];

    final ids = dirtyEntities.map((n) => n.id).toList();
    final tagsMap = await getTagsForNoteIds(ids);

    return dirtyEntities.map((n) {
      return NoteWithTags(note: n, tags: tagsMap[n.id] ?? []);
    }).toList();
  }

  /// Mark note as synced with given server revision
  Future<void> markNoteSynced({
    required String noteId,
    required int serverRevision,
    required DateTime syncedAt,
  }) async {
    await (update(notesTable)..where((n) => n.id.equals(noteId))).write(
      NotesTableCompanion(
        serverRevision: Value(serverRevision),
        isDirty: const Value(false),
        syncedAt: Value(syncedAt),
      ),
    );
  }

  /// Gets a sync metadata value by key
  Future<String?> getSyncMetadata(String key) async {
    final row = await (select(
      syncMetadataTable,
    )..where((t) => t.key.equals(key))).getSingleOrNull();
    return row?.value;
  }

  /// Sets a sync metadata value
  Future<void> setSyncMetadata(String key, String value) async {
    await into(syncMetadataTable).insertOnConflictUpdate(
      SyncMetadataTableCompanion.insert(
        key: key,
        value: value,
        updatedAt: DateTime.now(),
      ),
    );
  }

  /// Deletes a sync metadata value by key
  Future<void> deleteSyncMetadata(String key) async {
    await (delete(syncMetadataTable)..where((t) => t.key.equals(key))).go();
  }

  /// Gets the persistent installation device ID, or creates and stores one if absent.
  Future<String> getOrCreateDeviceId() async {
    final existing = await getSyncMetadata('device_id');
    if (existing != null && existing.trim().isNotEmpty) {
      return existing.trim();
    }
    const uuid = Uuid();
    final newDeviceId = uuid.v4();
    await setSyncMetadata('device_id', newDeviceId);
    return newDeviceId;
  }

  /// Returns the count of pending unsynced local mutations (dirty notes, dirty tags, pending deletions).
  Future<int> getUnsyncedChangesCount() async {
    final dirtyNotes = await getDirtyNotes();
    final dirtyTags = await getDirtyTags();
    final dirtyPlaceAliases = await getDirtyPlaceAliases();
    final pendingQueue = await getPendingSyncQueue();
    return dirtyNotes.length +
        dirtyTags.length +
        dirtyPlaceAliases.length +
        pendingQueue.length;
  }

  /// Explicitly and irreversibly erases all local vault data from SQLite.
  /// Used exclusively by "Sign Out & Erase Local Data".
  Future<void> eraseAllLocalVaultData() async {
    await transaction(() async {
      for (final table in watchedImportTables) {
        await customStatement('DELETE FROM $table');
      }
      await delete(noteLinksTable).go();
      await delete(syncConflictsTable).go();
      await delete(documentOcrPagesTable).go();
      await delete(documentsTable).go();
      await delete(noteVersionsTable).go();
      await delete(attachmentOcrPagesTable).go();
      await delete(attachmentVariantsTable).go();
      await delete(attachmentsTable).go();
      await delete(syncQueueTable).go();
      await delete(syncMetadataTable).go();
      await delete(noteTagsTable).go();
      await delete(tagsTable).go();
      await delete(placeAliasesTable).go();
      await delete(quickCaptureDraftsTable).go();
      await customStatement('DELETE FROM email_import_preparations');
      await delete(templateFavoritesTable).go();
      await delete(noteTemplatesTable).go();
      await delete(notesTable).go();
      try {
        await customStatement('DELETE FROM note_search_prefix;');
      } catch (_) {}
      try {
        await customStatement('DELETE FROM note_search_content;');
      } catch (_) {}
      try {
        await customStatement('DELETE FROM tag_search;');
      } catch (_) {}
    });
  }

  /// Resets sync cursors in sync metadata to force clean initial pull or re-sync
  Future<void> resetSyncCursors() async {
    await (delete(syncMetadataTable)..where(
          (t) =>
              t.key.equals('sync_cursor') |
              t.key.equals('version_sync_cursor') |
              t.key.equals('tag_sync_cursor') |
              t.key.equals('place_alias_sync_cursor') |
              t.key.equals('ocr_sync_cursor'),
        ))
        .go();
  }

  /// Enqueue sync operation (e.g. permanent deletion tombstone)
  Future<void> enqueueSyncOperation(String noteId, String operation) async {
    const uuid = Uuid();
    await into(syncQueueTable).insert(
      SyncQueueTableCompanion.insert(
        id: uuid.v4(),
        noteId: noteId,
        operation: operation,
        createdAt: DateTime.now(),
      ),
    );
  }

  /// Get all pending sync queue entries
  Future<List<SyncQueueEntity>> getPendingSyncQueue() async {
    return (select(
      syncQueueTable,
    )..orderBy([(t) => OrderingTerm.asc(t.createdAt)])).get();
  }

  /// Remove processed sync queue entries
  Future<void> removeSyncQueueEntries(List<String> queueIds) async {
    if (queueIds.isEmpty) return;
    await (delete(syncQueueTable)..where((t) => t.id.isIn(queueIds))).go();
  }

  // ==========================================
  // COUNT QUERIES (REACTIVE STREAMS)
  // ==========================================

  /// Stream count of active notes (All Notes)
  Stream<int> watchActiveNotesCount() {
    final countExp = notesTable.id.count();
    final query = selectOnly(notesTable)
      ..where(
        notesTable.isArchived.equals(false) &
            notesTable.isTrashed.equals(false),
      )
      ..addColumns([countExp]);

    return query.watchSingle().map((row) => row.read(countExp) ?? 0);
  }

  /// Stream count of pinned active notes. Matches the "Pinned" smart view: a
  /// note counts if it is globally pinned OR pinned within any tag.
  Stream<int> watchPinnedNotesCount() {
    final countExp = notesTable.id.count();
    final tagPinnedSub = selectOnly(noteTagsTable)
      ..addColumns([noteTagsTable.noteId])
      ..where(
        noteTagsTable.noteId.equalsExp(notesTable.id) &
            noteTagsTable.isPinned.equals(true),
      );
    final query = selectOnly(notesTable)
      ..where(
        (notesTable.isPinned.equals(true) | existsQuery(tagPinnedSub)) &
            notesTable.isArchived.equals(false) &
            notesTable.isTrashed.equals(false),
      )
      ..addColumns([countExp]);

    return query.watchSingle().map((row) => row.read(countExp) ?? 0);
  }

  /// Stream count of archived notes
  Stream<int> watchArchivedNotesCount() {
    final countExp = notesTable.id.count();
    final query = selectOnly(notesTable)
      ..where(
        notesTable.isArchived.equals(true) & notesTable.isTrashed.equals(false),
      )
      ..addColumns([countExp]);

    return query.watchSingle().map((row) => row.read(countExp) ?? 0);
  }

  /// Stream count of trashed notes
  Stream<int> watchTrashedNotesCount() {
    final countExp = notesTable.id.count();
    final query = selectOnly(notesTable)
      ..where(notesTable.isTrashed.equals(true))
      ..addColumns([countExp]);

    return query.watchSingle().map((row) => row.read(countExp) ?? 0);
  }

  // ==========================================
  // TAG OPERATIONS
  // ==========================================

  /// SQL predicate matching [nameExpression] against [rootTag] and all of its
  /// descendants, without false positives such as `work` matching `workflow`.
  ///
  /// Exact equality handles the tag itself; the escaped `LIKE` prefix handles
  /// descendants. Backslash is used as the SQL `LIKE` escape character.
  Expression<bool> tagNameMatchesSubtree(
    Expression<String> nameExpression,
    String rootTag,
  ) {
    final root = TagParser.normalizeTag(rootTag);
    if (root.isEmpty) return const Constant(false);
    final escaped = root
        .replaceAll(r'\', r'\\')
        .replaceAll('%', r'\%')
        .replaceAll('_', r'\_');
    return nameExpression.equals(root) |
        nameExpression.like('$escaped/%', escapeChar: r'\');
  }

  /// Loads every non-deleted tag in [rootName]'s subtree, root first.
  Future<List<TagEntity>> _getSubtreeTags(String rootName) async {
    final root = TagParser.normalizeTag(rootName);
    if (root.isEmpty) return const [];
    final all = await (select(
      tagsTable,
    )..where((t) => t.isDeleted.equals(false))).get();
    final path = TagPath.tryParse(root);
    final subtree = all.where((tag) {
      if (tag.name == root) return true;
      if (path == null) return false;
      return tag.name.startsWith('$root/');
    }).toList();
    subtree.sort((a, b) => a.name.length.compareTo(b.name.length));
    return subtree;
  }

  /// Creates [name] and any missing path ancestors in one transaction/helper.
  Future<TagEntity> ensureTagPathExists(
    String name, {
    bool markDirty = true,
    String? icon,
    String? color,
    bool isPinned = false,
  }) {
    return transaction(
      () => _ensureTagPath(
        name,
        markDirty: markDirty,
        icon: icon,
        color: color,
        isPinned: isPinned,
      ),
    );
  }

  /// Internal, transaction-safe path creation. Callers that already run in a
  /// transaction should use this directly to avoid nested transactions.
  Future<TagEntity> _ensureTagPath(
    String name, {
    bool markDirty = true,
    String? icon,
    String? color,
    bool isPinned = false,
  }) async {
    final normalized = TagParser.normalizeTag(name);
    if (!TagParser.isValidTag(normalized)) {
      throw ArgumentError('Invalid tag name: $name');
    }
    final path = TagPath.parse(normalized);

    for (final ancestor in path.ancestors) {
      await _ensureSingleTag(
        ancestor.value,
        markDirty: markDirty,
        isAncestor: true,
      );
    }

    return _ensureSingleTag(
      normalized,
      markDirty: markDirty,
      icon: icon,
      color: color,
      isPinned: isPinned,
    );
  }

  /// Ensures every ancestor of [name] exists without creating the leaf itself.
  Future<void> _ensureAncestorsFor(
    String name, {
    required bool markDirty,
  }) async {
    final normalized = TagParser.normalizeTag(name);
    final path = TagPath.tryParse(normalized);
    if (path == null) return;
    for (final ancestor in path.ancestors) {
      await _ensureSingleTag(
        ancestor.value,
        markDirty: markDirty,
        isAncestor: true,
      );
    }
  }

  /// Hydrates missing ancestors for a remotely pulled tag.
  ///
  /// A child can arrive before its ancestors. Missing ancestors are inserted as
  /// ordinary dirty tag rows so they sync normally. Existing rows (including
  /// tombstones) are left untouched: a remote tombstone stays authoritative.
  Future<void> _ensureAncestorsForSynced(String name) async {
    final path = TagPath.tryParse(name);
    if (path == null) return;
    final now = DateTime.now();
    for (final ancestor in path.ancestors) {
      final existing = await (select(
        tagsTable,
      )..where((t) => t.name.equals(ancestor.value))).getSingleOrNull();
      if (existing != null) continue;
      await into(tagsTable).insert(
        TagsTableCompanion.insert(
          id: TagParser.deterministicTagId(ancestor.value),
          name: ancestor.value,
          pinnedOrder: const Value(0),
          createdAt: Value(now),
          updatedAt: Value(now),
          isDirty: const Value(true),
        ),
        mode: InsertMode.insertOrIgnore,
      );
    }
  }

  Future<TagEntity> _ensureSingleTag(
    String normalizedName, {
    required bool markDirty,
    String? icon,
    String? color,
    bool isPinned = false,
    bool isAncestor = false,
  }) async {
    final existing = await (select(
      tagsTable,
    )..where((t) => t.name.equals(normalizedName))).getSingleOrNull();
    final now = DateTime.now();

    if (existing != null) {
      if (existing.isDeleted) {
        // During remote ingestion a tombstone is authoritative: do not
        // resurrect an ancestor just because a child arrived out of order.
        if (!markDirty) return existing;
        await (update(tagsTable)..where((t) => t.id.equals(existing.id))).write(
          TagsTableCompanion(
            isDeleted: const Value(false),
            deletedAt: const Value(null),
            icon: isAncestor
                ? const Value.absent()
                : Value(icon ?? existing.icon),
            color: isAncestor
                ? const Value.absent()
                : Value(color ?? existing.color),
            isPinned: isAncestor ? const Value.absent() : Value(isPinned),
            updatedAt: Value(now),
            isDirty: const Value(true),
          ),
        );
        return (await (select(
          tagsTable,
        )..where((t) => t.id.equals(existing.id))).getSingle());
      }
      return existing;
    }

    final id = TagParser.deterministicTagId(normalizedName);
    await into(tagsTable).insert(
      TagsTableCompanion.insert(
        id: id,
        name: normalizedName,
        icon: Value(isAncestor ? null : icon),
        color: Value(isAncestor ? null : color),
        isPinned: Value(isAncestor ? false : isPinned),
        pinnedOrder: const Value(0),
        createdAt: Value(now),
        updatedAt: Value(now),
        isDirty: Value(markDirty),
        serverRevision: const Value(0),
        isDeleted: const Value(false),
      ),
      mode: InsertMode.insertOrIgnore,
    );

    final created = await (select(
      tagsTable,
    )..where((t) => t.name.equals(normalizedName))).getSingleOrNull();
    if (created != null) return created;

    return TagEntity(
      id: id,
      name: normalizedName,
      icon: isAncestor ? null : icon,
      color: isAncestor ? null : color,
      isPinned: isAncestor ? false : isPinned,
      pinnedOrder: 0,
      createdAt: now,
      updatedAt: now,
      isDirty: markDirty,
      serverRevision: 0,
      isDeleted: false,
    );
  }

  /// Watches all tags with distinct active-note counts for each tag's subtree.
  ///
  /// Selecting a parent tag includes all descendants, so its count is the
  /// number of distinct active notes carrying the tag itself or any descendant.
  /// Missing ancestors are synthesized as implicit presentation rows so nested
  /// tags always appear in navigation; they are never persisted by this method.
  Stream<List<TagWithCount>> watchAllTagsWithCount() {
    final query = select(tagsTable).join([
      leftOuterJoin(noteTagsTable, noteTagsTable.tagId.equalsExp(tagsTable.id)),
      leftOuterJoin(notesTable, notesTable.id.equalsExp(noteTagsTable.noteId)),
    ]);

    query.where(tagsTable.isDeleted.equals(false));
    query.addColumns([
      noteTagsTable.noteId,
      notesTable.isArchived,
      notesTable.isTrashed,
    ]);

    return query.watch().map((rows) {
      final tagRows = <String, TagEntity>{};
      final ownNoteIds = <String, Set<String>>{};

      for (final row in rows) {
        final tag = row.readTable(tagsTable);
        tagRows[tag.name] = tag;

        final noteId = row.read(noteTagsTable.noteId);
        if (noteId == null) continue;
        final archived = row.read(notesTable.isArchived);
        final trashed = row.read(notesTable.isTrashed);
        if (archived == true || trashed == true) continue;
        ownNoteIds.putIfAbsent(tag.name, () => <String>{}).add(noteId);
      }

      // Aggregate each tag's own notes into itself and every ancestor path.
      final subtreeNotes = <String, Set<String>>{
        for (final name in tagRows.keys) name: <String>{},
      };
      for (final entry in ownNoteIds.entries) {
        final path = TagPath.tryParse(entry.key);
        final targets = <String>[
          entry.key,
          if (path != null) ...path.ancestorValues,
        ];
        for (final target in targets) {
          subtreeNotes
              .putIfAbsent(target, () => <String>{})
              .addAll(entry.value);
        }
      }

      // Synthesize missing ancestors with stable deterministic IDs.
      final now = DateTime.now();
      final implicitTags = <String, TagEntity>{};
      for (final tag in tagRows.values) {
        final path = TagPath.tryParse(tag.name);
        if (path == null) continue;
        for (final ancestor in path.ancestors) {
          final name = ancestor.value;
          if (tagRows.containsKey(name)) continue;
          final childCreatedAt = tag.createdAt ?? now;
          final childUpdatedAt = tag.updatedAt ?? now;
          final prior = implicitTags[name];
          final createdAt =
              prior?.createdAt == null ||
                  childCreatedAt.isBefore(prior!.createdAt!)
              ? childCreatedAt
              : prior.createdAt!;
          final updatedAt =
              prior?.updatedAt == null ||
                  childUpdatedAt.isAfter(prior!.updatedAt!)
              ? childUpdatedAt
              : prior.updatedAt!;
          implicitTags[name] = TagEntity(
            id: TagParser.deterministicTagId(name),
            name: name,
            isPinned: false,
            pinnedOrder: 0,
            createdAt: createdAt,
            updatedAt: updatedAt,
            isDirty: false,
            serverRevision: 0,
            isDeleted: false,
          );
        }
      }

      final result = <TagWithCount>[
        for (final tag in tagRows.values)
          TagWithCount(
            tag: tag,
            noteCount: subtreeNotes[tag.name]?.length ?? 0,
          ),
        for (final tag in implicitTags.values)
          TagWithCount(
            tag: tag,
            noteCount: subtreeNotes[tag.name]?.length ?? 0,
            isImplicit: true,
          ),
      ];

      result.sort((a, b) {
        if (a.isPinned != b.isPinned) return a.isPinned ? -1 : 1;
        if (a.isPinned && b.isPinned) {
          final order = a.pinnedOrder.compareTo(b.pinnedOrder);
          if (order != 0) return order;
        }
        final count = b.noteCount.compareTo(a.noteCount);
        if (count != 0) return count;
        return a.name.compareTo(b.name);
      });

      return result;
    });
  }

  /// Get all distinct active tag names, including implicit ancestor paths.
  Future<List<String>> getAllTagNames() async {
    final tags = await (select(
      tagsTable,
    )..where((t) => t.isDeleted.equals(false))).get();
    final names = <String>{};
    for (final tag in tags) {
      names.add(tag.name);
      final path = TagPath.tryParse(tag.name);
      if (path != null) names.addAll(path.ancestorValues);
    }
    final sorted = names.toList()..sort();
    return sorted;
  }

  /// Retrieves a tag by its stable ID
  Future<TagEntity?> getTagById(String id) {
    return (select(tagsTable)
          ..where((t) => t.id.equals(id) & t.isDeleted.equals(false)))
        .getSingleOrNull();
  }

  /// Retrieves a tag by its textual name
  Future<TagEntity?> getTagByName(String name) {
    final normalized = TagParser.normalizeTag(name);
    return (select(tagsTable)
          ..where((t) => t.name.equals(normalized) & t.isDeleted.equals(false)))
        .getSingleOrNull();
  }

  /// Creates a new tag or restores/updates existing.
  ///
  /// Nested paths automatically create every missing ancestor in the same
  /// transaction. Ancestors are ordinary tag entities but are not assigned to
  /// the note: only the requested leaf is associated with notes elsewhere.
  Future<TagEntity> createTag(
    String name, {
    String? icon,
    String? color,
    bool isPinned = false,
  }) {
    return ensureTagPathExists(
      name,
      markDirty: true,
      icon: icon,
      color: color,
      isPinned: isPinned,
    );
  }

  /// Renames a tag and propagates the change to all associated note Markdown.
  ///
  /// Nested tags rename as a branch: `work` → `job` also renames
  /// `work/projects` → `job/projects`, preserving each child tag's own ID,
  /// metadata, and note assignments. The whole local operation is transactional.
  Future<void> renameTag(String tagId, String newName) async {
    final normalizedNew = TagParser.normalizeTag(newName);
    if (!TagParser.isValidTag(normalizedNew)) {
      throw ArgumentError('Invalid tag name: $newName');
    }

    await transaction(() async {
      final tag = await (select(
        tagsTable,
      )..where((t) => t.id.equals(tagId))).getSingleOrNull();
      if (tag == null) return;
      final oldName = tag.name;
      if (oldName == normalizedNew) return;

      final oldPath = TagPath.tryParse(oldName);
      final newPath = TagPath.parse(normalizedNew);
      if (oldPath != null && newPath.isSelfOrDescendantOf(oldPath)) {
        throw StateError('A tag cannot be moved inside its own branch.');
      }

      final subtree = oldPath == null
          ? <TagEntity>[tag]
          : await _getSubtreeTags(oldName);
      if (subtree.isEmpty) return;

      final subtreeIds = subtree.map((t) => t.id).toSet();
      final renames = <String, String>{
        for (final item in subtree)
          item.name: oldPath == null
              ? normalizedNew
              : '$normalizedNew${item.name.substring(oldName.length)}',
      };

      // Reject collisions with tags outside the branch before mutating.
      for (final targetName in renames.values) {
        if (targetName == oldName) continue;
        final existing =
            await (select(tagsTable)..where(
                  (t) => t.name.equals(targetName) & t.isDeleted.equals(false),
                ))
                .getSingleOrNull();
        if (existing != null && !subtreeIds.contains(existing.id)) {
          throw StateError('A tag with name "$targetName" already exists.');
        }
      }

      final now = DateTime.now();

      // 1. Update tag names first so _syncNoteTags resolves the renamed rows
      //    instead of minting duplicates while notes are saved below.
      for (final item in subtree) {
        await (update(tagsTable)..where((t) => t.id.equals(item.id))).write(
          TagsTableCompanion(
            name: Value(renames[item.name]!),
            updatedAt: Value(now),
            isDirty: const Value(true),
          ),
        );
      }

      // 2. Ensure the new branch's ancestors exist (dirty, ordinary entities).
      await _ensureAncestorsFor(normalizedNew, markDirty: true);

      // 3. Rewrite note Markdown and per-tag pins in one pass per note.
      await _rewriteNotesForTagChanges(
        renames: renames,
        affectedTagIds: subtreeIds,
      );

      // 4. Remove old ancestors that no longer have children or note
      //    assignments, so renaming a branch does not leave empty paths behind.
      if (oldPath != null) {
        await _cleanupOldAncestors(oldPath);
      }
    });
  }

  /// Deletes ancestors of [oldPath] that became unused after a branch move.
  ///
  /// Walks from the deepest ancestor upward. Stops at the first ancestor that
  /// still has a live descendant or a direct note assignment, which also keeps
  /// all shallower ancestors alive.
  Future<void> _cleanupOldAncestors(TagPath oldPath) async {
    final liveTags = await (select(
      tagsTable,
    )..where((t) => t.isDeleted.equals(false))).get();

    for (final ancestor in oldPath.ancestors.reversed) {
      final tag = liveTags
          .where((candidate) => candidate.name == ancestor.value)
          .firstOrNull;
      if (tag == null) continue;

      final hasChild = liveTags.any(
        (candidate) => candidate.name.startsWith('${ancestor.value}/'),
      );
      if (hasChild) break;

      final assignment =
          await (select(noteTagsTable)
                ..where((nt) => nt.tagId.equals(tag.id))
                ..limit(1))
              .getSingleOrNull();
      if (assignment != null) break;

      await _deleteTagRows([tag]);
      liveTags.removeWhere((candidate) => candidate.id == tag.id);
    }
  }

  /// Moves a tag branch under [newParentName], preserving its leaf segment.
  ///
  /// Passing an empty [newParentName] promotes the branch to the top level.
  /// This is a local transactional rename; distributed atomicity is not claimed
  /// (each renamed tag syncs as its own entity).
  Future<void> moveTag(String tagId, String newParentName) async {
    final tag = await (select(
      tagsTable,
    )..where((t) => t.id.equals(tagId))).getSingleOrNull();
    if (tag == null) return;
    final path = TagPath.tryParse(tag.name);
    if (path == null) {
      throw ArgumentError.value(
        tag.name,
        'tagId',
        'Cannot move a malformed tag path',
      );
    }
    final normalizedParent = TagParser.normalizeTag(newParentName);
    final target = normalizedParent.isEmpty
        ? path.leaf
        : '$normalizedParent/${path.leaf}';
    await renameTag(tagId, target);
  }

  /// Rewrites Markdown hashtags and per-tag pins for a set of tag changes.
  ///
  /// [renames] maps old full tag names to new full names. [removals] contains
  /// tags to strip. Only affected notes are visited; unrelated text, headings,
  /// code blocks, and inline code are preserved by [TagParser].
  Future<void> _rewriteNotesForTagChanges({
    Map<String, String> renames = const {},
    Set<String> removals = const {},
    Set<String> affectedTagIds = const {},
  }) async {
    if (renames.isEmpty && removals.isEmpty) return;

    final affectedNames = <String>{...renames.keys, ...removals};

    final noteIds = <String>{};
    if (affectedTagIds.isNotEmpty) {
      final noteRows = await (select(
        noteTagsTable,
      )..where((nt) => nt.tagId.isIn(affectedTagIds))).get();
      noteIds.addAll(noteRows.map((r) => r.noteId));
    }
    for (final name in affectedNames) {
      final escaped = name.replaceAll('%', r'\%').replaceAll('_', r'\_');
      final notesWithText =
          await (select(notesTable)..where(
                (n) =>
                    n.title.like('%$escaped%', escapeChar: r'\') |
                    n.content.like('%$escaped%', escapeChar: r'\'),
              ))
              .get();
      noteIds.addAll(notesWithText.map((n) => n.id));
    }
    if (noteIds.isEmpty) return;

    final renameEntries = renames.entries.toList()
      ..sort((a, b) => a.key.length.compareTo(b.key.length));
    final removalNames = removals.toList()
      ..sort((a, b) => b.length.compareTo(a.length));

    final now = DateTime.now();
    for (final noteId in noteIds) {
      final note = await (select(
        notesTable,
      )..where((n) => n.id.equals(noteId))).getSingleOrNull();
      if (note == null) continue;

      var newTitle = note.title;
      var newContent = note.content;
      for (final entry in renameEntries) {
        newTitle = TagParser.renameTagInText(newTitle, entry.key, entry.value);
        newContent = TagParser.renameTagInText(
          newContent,
          entry.key,
          entry.value,
        );
      }
      for (final name in removalNames) {
        newTitle = TagParser.removeTagFromText(newTitle, name);
        newContent = TagParser.removeTagFromText(newContent, name);
      }

      final priorPins = _decodePinnedTags(note.pinnedTags);
      final newPins = <String>{};
      for (final pin in priorPins) {
        final normalized = TagParser.normalizeTag(pin);
        if (removals.contains(normalized)) continue;
        newPins.add(renames[normalized] ?? normalized);
      }

      final pinsChanged =
          newPins.length != priorPins.length ||
          !newPins.every(priorPins.contains);

      if (newTitle != note.title || newContent != note.content || pinsChanged) {
        await saveNote(
          id: note.id,
          title: newTitle,
          content: newContent,
          createdAt: note.createdAt,
          updatedAt: now,
          isPinned: note.isPinned,
          isArchived: note.isArchived,
          isTrashed: note.isTrashed,
          deletedAt: note.deletedAt,
          pinnedTags: newPins.toList(),
          isDirty: true,
        );
      }
    }
  }

  /// Deletes a tag and removes it from note Markdown without deleting notes.
  ///
  /// For a tag with descendants, the default [mode] removes the whole branch.
  /// [TagBranchDeleteMode.moveChildrenUp] instead promotes direct children by
  /// removing the deleted tag's segment from their paths.
  Future<void> deleteTag(
    String tagId, {
    TagBranchDeleteMode mode = TagBranchDeleteMode.deleteBranch,
  }) async {
    await transaction(() async {
      final tag = await (select(
        tagsTable,
      )..where((t) => t.id.equals(tagId))).getSingleOrNull();
      if (tag == null) return;

      final allTags = await (select(
        tagsTable,
      )..where((t) => t.isDeleted.equals(false))).get();
      final rootPath = TagPath.tryParse(tag.name);

      if (mode == TagBranchDeleteMode.deleteBranch || rootPath == null) {
        final subtree = await _getSubtreeTags(tag.name);
        final ids = subtree.map((t) => t.id).toSet();
        await _rewriteNotesForTagChanges(
          removals: subtree.map((t) => t.name).toSet(),
          affectedTagIds: ids,
        );
        await _deleteTagRows(subtree);
        return;
      }

      final directChildren = allTags.where((candidate) {
        final childPath = TagPath.tryParse(candidate.name);
        return childPath?.parentValue == tag.name;
      }).toList();

      if (directChildren.isEmpty) {
        await _rewriteNotesForTagChanges(
          removals: {tag.name},
          affectedTagIds: {tag.id},
        );
        await _deleteTagRows([tag]);
        return;
      }

      // Build child-subtree renames: a/b/c -> b/c when deleting a.
      final subtreeIds = <String>{tag.id};
      final renames = <String, String>{};
      for (final child in directChildren) {
        final childPath = TagPath.parse(child.name);
        final promoted = childPath.segments.sublist(1).join('/');
        for (final item in allTags) {
          if (item.name != child.name &&
              !item.name.startsWith('${child.name}/')) {
            continue;
          }
          subtreeIds.add(item.id);
          final suffix = item.name.substring(child.name.length);
          renames[item.name] = '$promoted$suffix';
        }
      }

      // Reject collisions with tags outside the affected branch.
      for (final targetName in renames.values) {
        final existing =
            await (select(tagsTable)..where(
                  (t) => t.name.equals(targetName) & t.isDeleted.equals(false),
                ))
                .getSingleOrNull();
        if (existing != null && !subtreeIds.contains(existing.id)) {
          throw StateError('A tag with name "$targetName" already exists.');
        }
      }

      final now = DateTime.now();
      for (final entry in renames.entries) {
        final source = allTags.firstWhere((t) => t.name == entry.key);
        await (update(tagsTable)..where((t) => t.id.equals(source.id))).write(
          TagsTableCompanion(
            name: Value(entry.value),
            updatedAt: Value(now),
            isDirty: const Value(true),
          ),
        );
      }
      for (final targetName in renames.values) {
        await _ensureAncestorsFor(targetName, markDirty: true);
      }

      await _rewriteNotesForTagChanges(
        renames: renames,
        removals: {tag.name},
        affectedTagIds: subtreeIds,
      );
      await _deleteTagRows([tag]);
    });
  }

  /// Removes or tombstones [tags] and all their note assignments.
  Future<void> _deleteTagRows(List<TagEntity> tags) async {
    if (tags.isEmpty) return;
    final now = DateTime.now();
    final ids = tags.map((t) => t.id).toSet();
    await (delete(noteTagsTable)..where((nt) => nt.tagId.isIn(ids))).go();

    final syncCursor = await getSyncMetadata('tag_sync_cursor');
    for (final tag in tags) {
      if (tag.serverRevision > 0 ||
          tag.syncedAt != null ||
          syncCursor != null) {
        await (update(tagsTable)..where((t) => t.id.equals(tag.id))).write(
          TagsTableCompanion(
            isDeleted: const Value(true),
            deletedAt: Value(now),
            isDirty: const Value(true),
            updatedAt: Value(now),
          ),
        );
      } else {
        await (delete(tagsTable)..where((t) => t.id.equals(tag.id))).go();
      }
    }
  }

  /// Merges the source tag branch into the destination tag branch.
  ///
  /// A source branch `work` merged into `archive` rewrites `work/projects` to
  /// `archive/projects`, not all descendants into the parent tag. Existing
  /// target names are reconciled by moving note assignments, matching the
  /// single-tag merge behavior.
  Future<void> mergeTags(String sourceTagId, String destinationTagId) async {
    if (sourceTagId == destinationTagId) return;

    await transaction(() async {
      final sourceTag = await (select(
        tagsTable,
      )..where((t) => t.id.equals(sourceTagId))).getSingleOrNull();
      final destTag = await (select(
        tagsTable,
      )..where((t) => t.id.equals(destinationTagId))).getSingleOrNull();
      if (sourceTag == null || destTag == null) return;

      final sourcePath = TagPath.tryParse(sourceTag.name);
      final destPath = TagPath.tryParse(destTag.name);
      if (sourcePath != null &&
          destPath != null &&
          destPath.isSelfOrDescendantOf(sourcePath)) {
        throw StateError('Cannot merge a tag into its own branch.');
      }

      final subtree = sourcePath == null
          ? <TagEntity>[sourceTag]
          : await _getSubtreeTags(sourceTag.name);
      final subtreeIds = subtree.map((t) => t.id).toSet();
      final renames = <String, String>{
        for (final item in subtree)
          item.name: sourcePath == null
              ? destTag.name
              : '${destTag.name}${item.name.substring(sourceTag.name.length)}',
      };

      final existingByName = {
        for (final tag in await (select(
          tagsTable,
        )..where((t) => t.isDeleted.equals(false))).get())
          tag.name: tag,
      };

      final now = DateTime.now();
      final conflicted = <TagEntity>[];

      // Rename non-conflicting source rows in place first so their IDs,
      // metadata, and sync state survive the merge.
      for (final item in subtree) {
        final targetName = renames[item.name]!;
        if (targetName == item.name) continue;
        final existing = existingByName[targetName];
        if (existing != null && existing.id != item.id) {
          conflicted.add(item);
          continue;
        }
        await (update(tagsTable)..where((t) => t.id.equals(item.id))).write(
          TagsTableCompanion(
            name: Value(targetName),
            updatedAt: Value(now),
            isDirty: const Value(true),
          ),
        );
        existingByName[targetName] = item.copyWith(name: targetName);
      }

      await _ensureAncestorsFor(destTag.name, markDirty: true);
      for (final targetName in renames.values) {
        await _ensureAncestorsFor(targetName, markDirty: true);
      }

      await _rewriteNotesForTagChanges(
        renames: renames,
        affectedTagIds: subtreeIds,
      );

      // Source tags whose target already existed are folded into it.
      for (final item in conflicted) {
        final targetName = renames[item.name]!;
        final target =
            await (select(tagsTable)..where(
                  (t) => t.name.equals(targetName) & t.isDeleted.equals(false),
                ))
                .getSingleOrNull();
        if (target == null) continue;

        final sourceRows = await (select(
          noteTagsTable,
        )..where((nt) => nt.tagId.equals(item.id))).get();
        for (final row in sourceRows) {
          await into(noteTagsTable).insertOnConflictUpdate(
            NoteTagsTableCompanion.insert(
              noteId: row.noteId,
              tagId: target.id,
              isPinned: Value(row.isPinned),
            ),
          );
        }
        await _deleteTagRows([item]);
      }
    });
  }

  /// Pins or unpins a tag
  Future<void> pinTag(String tagId, bool isPinned) async {
    int nextOrder = 0;
    if (isPinned) {
      final pinnedTags =
          await (select(tagsTable)
                ..where(
                  (t) => t.isPinned.equals(true) & t.isDeleted.equals(false),
                )
                ..orderBy([(t) => OrderingTerm.desc(t.pinnedOrder)]))
              .get();
      if (pinnedTags.isNotEmpty) {
        nextOrder = pinnedTags.first.pinnedOrder + 1;
      }
    }

    await (update(tagsTable)..where((t) => t.id.equals(tagId))).write(
      TagsTableCompanion(
        isPinned: Value(isPinned),
        pinnedOrder: Value(nextOrder),
        updatedAt: Value(DateTime.now()),
        isDirty: const Value(true),
      ),
    );
  }

  /// Reorders pinned tags by their specified list of IDs
  Future<void> reorderPinnedTags(List<String> orderedTagIds) async {
    await transaction(() async {
      final now = DateTime.now();
      for (var i = 0; i < orderedTagIds.length; i++) {
        await (update(
          tagsTable,
        )..where((t) => t.id.equals(orderedTagIds[i]))).write(
          TagsTableCompanion(
            pinnedOrder: Value(i),
            updatedAt: Value(now),
            isDirty: const Value(true),
          ),
        );
      }
    });
  }

  /// Updates a tag's vector icon identifier
  Future<void> setTagIcon(String tagId, String? icon) async {
    await (update(tagsTable)..where((t) => t.id.equals(tagId))).write(
      TagsTableCompanion(
        icon: Value(icon),
        updatedAt: Value(DateTime.now()),
        isDirty: const Value(true),
      ),
    );
  }

  /// Updates a tag's color accent identifier
  Future<void> setTagColor(String tagId, String? color) async {
    await (update(tagsTable)..where((t) => t.id.equals(tagId))).write(
      TagsTableCompanion(
        color: Value(color),
        updatedAt: Value(DateTime.now()),
        isDirty: const Value(true),
      ),
    );
  }

  /// Returns all tags pending synchronization
  Future<List<TagEntity>> getDirtyTags() async {
    return (select(tagsTable)..where((t) => t.isDirty.equals(true))).get();
  }

  /// Marks a tag as successfully synced with the server revision
  Future<void> markTagSynced({
    required String tagId,
    required int serverRevision,
    required DateTime syncedAt,
  }) async {
    final tag = await (select(
      tagsTable,
    )..where((t) => t.id.equals(tagId))).getSingleOrNull();
    if (tag == null) return;
    if (tag.isDeleted) {
      await (delete(tagsTable)..where((t) => t.id.equals(tagId))).go();
    } else {
      await (update(tagsTable)..where((t) => t.id.equals(tagId))).write(
        TagsTableCompanion(
          isDirty: const Value(false),
          serverRevision: Value(serverRevision),
          syncedAt: Value(syncedAt),
        ),
      );
    }
  }

  /// Upserts a tag pulled from remote synchronization
  Future<void> upsertSyncedTag({
    required String id,
    required String name,
    String? renamedFrom,
    String? renamedTo,
    String? icon,
    String? color,
    bool clearIcon = false,
    bool clearColor = false,
    required bool isPinned,
    required int pinnedOrder,
    required DateTime createdAt,
    required DateTime updatedAt,
    required int serverRevision,
    required bool isDeleted,
    DateTime? deletedAt,
  }) async {
    await transaction(() async {
      final normalizedName = TagParser.normalizeTag(name);
      final existingById = await (select(
        tagsTable,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      final existingByName = normalizedName.isNotEmpty
          ? await (select(
              tagsTable,
            )..where((t) => t.name.equals(normalizedName))).getSingleOrNull()
          : null;

      // Children may arrive before their ancestors when pulling from another
      // device. Hydrate missing ancestors (never resurrecting tombstones).
      if (!isDeleted && normalizedName.isNotEmpty) {
        await _ensureAncestorsForSynced(normalizedName);
      }

      // If the incoming tag is an explicit rename of a previous tag name
      if (renamedFrom != null &&
          renamedFrom.isNotEmpty &&
          renamedFrom != normalizedName) {
        final oldName = TagParser.normalizeTag(renamedFrom);
        final oldTag = await (select(
          tagsTable,
        )..where((t) => t.name.equals(oldName))).getSingleOrNull();

        final noteRows = oldTag != null
            ? await (select(
                noteTagsTable,
              )..where((nt) => nt.tagId.equals(oldTag.id))).get()
            : <NoteTagEntity>[];
        final taggedNoteIds = noteRows.map((r) => r.noteId).toSet();

        final notesWithText =
            await (select(notesTable)..where(
                  (n) =>
                      n.title.like('%$oldName%') | n.content.like('%$oldName%'),
                ))
                .get();
        final textNoteIds = notesWithText.map((n) => n.id).toSet();
        final allNoteIds = taggedNoteIds.union(textNoteIds);

        final now = DateTime.now();
        for (final noteId in allNoteIds) {
          final note = await (select(
            notesTable,
          )..where((n) => n.id.equals(noteId))).getSingleOrNull();
          if (note == null) continue;

          final newTitle = TagParser.renameTagInText(
            note.title,
            oldName,
            normalizedName,
          );
          final newContent = TagParser.renameTagInText(
            note.content,
            oldName,
            normalizedName,
          );

          if (newTitle != note.title || newContent != note.content) {
            await saveNote(
              id: note.id,
              title: newTitle,
              content: newContent,
              createdAt: note.createdAt,
              updatedAt: now,
              isPinned: note.isPinned,
              isArchived: note.isArchived,
              isTrashed: note.isTrashed,
              deletedAt: note.deletedAt,
              isDirty: false,
            );
          }
        }

        if (oldTag != null) {
          await (delete(
            noteTagsTable,
          )..where((nt) => nt.tagId.equals(oldTag.id))).go();
          await (delete(tagsTable)..where((t) => t.id.equals(oldTag.id))).go();
        }
      }

      if (isDeleted) {
        final targetTag = existingById ?? existingByName;
        final targetName = (targetTag?.name.isNotEmpty == true)
            ? targetTag!.name
            : normalizedName;
        final targetId = targetTag?.id ?? id;

        // 1. Remove or rename this tag in all notes in Markdown and search index on this device
        if (targetName.isNotEmpty) {
          final noteRows = await (select(
            noteTagsTable,
          )..where((nt) => nt.tagId.equals(targetId))).get();
          final taggedNoteIds = noteRows.map((r) => r.noteId).toSet();

          final notesWithText =
              await (select(notesTable)..where(
                    (n) =>
                        n.title.like('%$targetName%') |
                        n.content.like('%$targetName%'),
                  ))
                  .get();
          final textNoteIds = notesWithText.map((n) => n.id).toSet();
          final allNoteIds = taggedNoteIds.union(textNoteIds);

          final now = DateTime.now();
          for (final noteId in allNoteIds) {
            final note = await (select(
              notesTable,
            )..where((n) => n.id.equals(noteId))).getSingleOrNull();
            if (note == null) continue;

            final String newTitle;
            final String newContent;
            if (renamedTo != null && renamedTo.isNotEmpty) {
              newTitle = TagParser.renameTagInText(
                note.title,
                targetName,
                renamedTo,
              );
              newContent = TagParser.renameTagInText(
                note.content,
                targetName,
                renamedTo,
              );
            } else {
              newTitle = TagParser.removeTagFromText(note.title, targetName);
              newContent = TagParser.removeTagFromText(
                note.content,
                targetName,
              );
            }

            if (newTitle != note.title || newContent != note.content) {
              await saveNote(
                id: note.id,
                title: newTitle,
                content: newContent,
                createdAt: note.createdAt,
                updatedAt: now,
                isPinned: note.isPinned,
                isArchived: note.isArchived,
                isTrashed: note.isTrashed,
                deletedAt: note.deletedAt,
                isDirty: false, // Pulled change: do not mark dirty
              );
            }
          }
        }

        // 2. Cascade delete tag and noteTags relations
        await (delete(
          noteTagsTable,
        )..where((nt) => nt.tagId.equals(targetId))).go();
        if (existingById != null) {
          await (delete(
            tagsTable,
          )..where((t) => t.id.equals(existingById.id))).go();
        }
        if (existingByName != null &&
            existingByName.id != (existingById?.id ?? '')) {
          await (delete(
            tagsTable,
          )..where((t) => t.id.equals(existingByName.id))).go();
        }
        return;
      }

      // If local tag has pending unsynced dirty changes and was updated more recently, keep local dirty edits
      if (existingById != null && existingById.isDirty) {
        if (existingById.updatedAt != null &&
            existingById.updatedAt!.isAfter(updatedAt)) {
          return;
        }
      }

      // Propagate remote rename to local notes if existing tag had a different name
      final oldName =
          (existingById != null &&
              existingById.name.isNotEmpty &&
              existingById.name != normalizedName &&
              normalizedName.isNotEmpty)
          ? existingById.name
          : null;

      // Compute effective icon and color considering explicit clearing flags
      final priorForTag = existingById ?? existingByName;
      final String? effectiveIcon;
      if (clearIcon) {
        effectiveIcon = null;
      } else {
        effectiveIcon = icon ?? priorForTag?.icon;
      }

      final String? effectiveColor;
      if (clearColor) {
        effectiveColor = null;
      } else {
        effectiveColor = color ?? priorForTag?.color;
      }

      // If a tag with the same name exists with a different ID (e.g. created offline on two devices)
      if (existingByName != null && existingByName.id != id) {
        // 1. Temporarily rename the old tag so normalizedName is available for the canonical remote ID without violating UNIQUE(name)
        final tempName = '${normalizedName}_merging_${existingByName.id}';
        await (update(tagsTable)..where((t) => t.id.equals(existingByName.id)))
            .write(TagsTableCompanion(name: Value(tempName)));

        // 2. Insert the canonical remote tag into tagsTable so it exists before referencing it in noteTagsTable
        await into(tagsTable).insertOnConflictUpdate(
          TagsTableCompanion(
            id: Value(id),
            name: Value(normalizedName),
            icon: Value(effectiveIcon),
            color: Value(effectiveColor),
            isPinned: Value(isPinned),
            pinnedOrder: Value(pinnedOrder),
            createdAt: Value(createdAt),
            updatedAt: Value(updatedAt),
            isDirty: const Value(false),
            serverRevision: Value(serverRevision),
            syncedAt: Value(DateTime.now()),
            isDeleted: const Value(false),
            deletedAt: const Value(null),
          ),
        );

        // 3. Re-link noteTags to the canonical remote ID, ensuring the referenced note still exists
        final noteRows = await (select(
          noteTagsTable,
        )..where((nt) => nt.tagId.equals(existingByName.id))).get();
        for (final row in noteRows) {
          final noteExists = await (select(
            notesTable,
          )..where((n) => n.id.equals(row.noteId))).getSingleOrNull();
          if (noteExists != null) {
            await into(noteTagsTable).insertOnConflictUpdate(
              NoteTagsTableCompanion.insert(
                noteId: row.noteId,
                tagId: id,
                isPinned: Value(row.isPinned),
              ),
            );
          }
        }
        await (delete(
          noteTagsTable,
        )..where((nt) => nt.tagId.equals(existingByName.id))).go();
        await (delete(
          tagsTable,
        )..where((t) => t.id.equals(existingByName.id))).go();
      } else {
        await into(tagsTable).insertOnConflictUpdate(
          TagsTableCompanion(
            id: Value(id),
            name: Value(normalizedName),
            icon: Value(effectiveIcon),
            color: Value(effectiveColor),
            isPinned: Value(isPinned),
            pinnedOrder: Value(pinnedOrder),
            createdAt: Value(createdAt),
            updatedAt: Value(updatedAt),
            isDirty: const Value(false),
            serverRevision: Value(serverRevision),
            syncedAt: Value(DateTime.now()),
            isDeleted: const Value(false),
            deletedAt: const Value(null),
          ),
        );
      }

      // Propagate remote rename to local notes if existing tag had a different name
      if (oldName != null) {
        final noteRows = await (select(
          noteTagsTable,
        )..where((nt) => nt.tagId.equals(id))).get();
        final taggedNoteIds = noteRows.map((r) => r.noteId).toSet();
        final notesWithText =
            await (select(notesTable)..where(
                  (n) =>
                      n.title.like('%$oldName%') | n.content.like('%$oldName%'),
                ))
                .get();
        final allNoteIds = taggedNoteIds.union(
          notesWithText.map((n) => n.id).toSet(),
        );

        final now = DateTime.now();
        for (final noteId in allNoteIds) {
          final note = await (select(
            notesTable,
          )..where((n) => n.id.equals(noteId))).getSingleOrNull();
          if (note == null) continue;

          final newTitle = TagParser.renameTagInText(
            note.title,
            oldName,
            normalizedName,
          );
          final newContent = TagParser.renameTagInText(
            note.content,
            oldName,
            normalizedName,
          );

          if (newTitle != note.title || newContent != note.content) {
            await saveNote(
              id: note.id,
              title: newTitle,
              content: newContent,
              createdAt: note.createdAt,
              updatedAt: now,
              isPinned: note.isPinned,
              isArchived: note.isArchived,
              isTrashed: note.isTrashed,
              deletedAt: note.deletedAt,
              isDirty: false,
            );
          }
        }
      }
    });
  }

  // ==========================================
  // PLACE ALIASES (§2.3 — synced, encrypted, crypto-blind merge/rename map)
  // ==========================================

  /// All non-tombstoned place-alias rows (used to rebuild the in-memory map and
  /// for backup export).
  Future<List<PlaceAliasEntity>> getAllPlaceAliases() async {
    return (select(
      placeAliasesTable,
    )..where((t) => t.isDeleted.equals(false))).get();
  }

  /// All place-alias rows pending synchronization (including tombstones).
  Future<List<PlaceAliasEntity>> getDirtyPlaceAliases() async {
    return (select(
      placeAliasesTable,
    )..where((t) => t.isDirty.equals(true))).get();
  }

  /// Write-through upsert of a locally-mutated place alias. Marks the row dirty
  /// and bumps [updatedAt]; preserves [createdAt] and [serverRevision] of any
  /// existing row so sync can send a correct baseRevision.
  Future<void> putLocalPlaceAlias({
    required String id,
    required String contentCiphertext,
    required String contentNonce,
    int contentVersion = 1,
    int encryptionKeyVersion = 1,
  }) async {
    final existing = await (select(
      placeAliasesTable,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    final now = DateTime.now();
    await into(placeAliasesTable).insertOnConflictUpdate(
      PlaceAliasesTableCompanion(
        id: Value(id),
        contentCiphertext: Value(contentCiphertext),
        contentNonce: Value(contentNonce),
        contentVersion: Value(contentVersion),
        encryptionKeyVersion: Value(encryptionKeyVersion),
        createdAt: Value(existing?.createdAt ?? now),
        updatedAt: Value(now),
        isDirty: const Value(true),
        serverRevision: Value(existing?.serverRevision ?? 0),
        isDeleted: const Value(false),
        deletedAt: const Value(null),
      ),
    );
  }

  /// Soft-deletes a place alias as a tombstone so the removal propagates on the
  /// next sync. When the row was never synced (serverRevision 0) and does not
  /// exist, this is a no-op. Returns true when a tombstone was written.
  Future<bool> tombstoneLocalPlaceAlias(String id) async {
    final existing = await (select(
      placeAliasesTable,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    if (existing == null) return false;
    if (existing.serverRevision == 0) {
      // Never reached the server → just drop it; nothing to tombstone remotely.
      await (delete(placeAliasesTable)..where((t) => t.id.equals(id))).go();
      return true;
    }
    await (update(placeAliasesTable)..where((t) => t.id.equals(id))).write(
      PlaceAliasesTableCompanion(
        isDeleted: const Value(true),
        deletedAt: Value(DateTime.now()),
        updatedAt: Value(DateTime.now()),
        isDirty: const Value(true),
      ),
    );
    return true;
  }

  /// Marks a place alias as successfully synced with the server revision. A
  /// confirmed tombstone is removed permanently (mirrors [markTagSynced]).
  Future<void> markPlaceAliasSynced({
    required String id,
    required int serverRevision,
    required DateTime syncedAt,
  }) async {
    final row = await (select(
      placeAliasesTable,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
    if (row == null) return;
    if (row.isDeleted) {
      await (delete(placeAliasesTable)..where((t) => t.id.equals(id))).go();
    } else {
      await (update(placeAliasesTable)..where((t) => t.id.equals(id))).write(
        PlaceAliasesTableCompanion(
          isDirty: const Value(false),
          serverRevision: Value(serverRevision),
          syncedAt: Value(syncedAt),
        ),
      );
    }
  }

  /// Upserts a place alias pulled from remote synchronization. Convergent and
  /// order-independent: because the id is deterministic, same-id reconciliation
  /// is the normal case. A local dirty row that was updated more recently keeps
  /// its pending edit (last-writer-wins by [updatedAt]), so reordered pulls
  /// never clobber unsynced local intent.
  Future<void> upsertSyncedPlaceAlias({
    required String id,
    required String contentCiphertext,
    required String contentNonce,
    int contentVersion = 1,
    int encryptionKeyVersion = 1,
    required DateTime createdAt,
    required DateTime updatedAt,
    required int serverRevision,
    required bool isDeleted,
    DateTime? deletedAt,
  }) async {
    await transaction(() async {
      final existing = await (select(
        placeAliasesTable,
      )..where((t) => t.id.equals(id))).getSingleOrNull();

      if (isDeleted) {
        // A remote tombstone wins unless we hold a newer local dirty edit.
        if (existing != null &&
            existing.isDirty &&
            !existing.isDeleted &&
            existing.updatedAt != null &&
            existing.updatedAt!.isAfter(updatedAt)) {
          return;
        }
        if (existing != null) {
          await (delete(placeAliasesTable)..where((t) => t.id.equals(id))).go();
        }
        return;
      }

      // Keep a newer local dirty edit over an older remote change.
      if (existing != null &&
          existing.isDirty &&
          existing.updatedAt != null &&
          existing.updatedAt!.isAfter(updatedAt)) {
        return;
      }

      await into(placeAliasesTable).insertOnConflictUpdate(
        PlaceAliasesTableCompanion(
          id: Value(id),
          contentCiphertext: Value(contentCiphertext),
          contentNonce: Value(contentNonce),
          contentVersion: Value(contentVersion),
          encryptionKeyVersion: Value(encryptionKeyVersion),
          createdAt: Value(createdAt),
          updatedAt: Value(updatedAt),
          isDirty: const Value(false),
          serverRevision: Value(serverRevision),
          syncedAt: Value(DateTime.now()),
          isDeleted: const Value(false),
          deletedAt: const Value(null),
        ),
      );
    });
  }

  // ==========================================
  // INTERNAL HELPERS
  // ==========================================

  Future<List<TagEntity>> _getTagsForNote(String noteId) async {
    final query = select(tagsTable).join([
      innerJoin(noteTagsTable, noteTagsTable.tagId.equalsExp(tagsTable.id)),
    ])..where(noteTagsTable.noteId.equals(noteId));

    final rows = await query.get();
    return rows.map((row) => row.readTable(tagsTable)).toList();
  }

  Future<Map<String, List<TagEntity>>> getTagsForNoteIds(
    List<String> noteIds,
  ) async {
    if (noteIds.isEmpty) return {};

    final query = select(tagsTable).join([
      innerJoin(noteTagsTable, noteTagsTable.tagId.equalsExp(tagsTable.id)),
    ])..where(noteTagsTable.noteId.isIn(noteIds));

    final rows = await query.get();
    final map = <String, List<TagEntity>>{};

    for (final row in rows) {
      final noteId = row.readTable(noteTagsTable).noteId;
      final tag = row.readTable(tagsTable);
      map.putIfAbsent(noteId, () => []).add(tag);
    }

    return map;
  }

  Future<void> _syncNoteTags(
    String noteId,
    List<String> tagNames, {
    Set<String> pinnedNames = const {},
    bool isSyncIngestion = false,
  }) async {
    final normalized = tagNames
        .map(TagParser.normalizeTag)
        .where(TagParser.isValidTag)
        .toSet()
        .toList();

    await (delete(noteTagsTable)..where((nt) => nt.noteId.equals(noteId))).go();

    if (normalized.isEmpty) {
      return;
    }

    for (final tagName in normalized) {
      // Nested tags carry their hierarchy in the name. Ensure ancestors exist
      // as ordinary tag rows without assigning them to this note.
      if (isSyncIngestion) {
        await _ensureAncestorsForSynced(tagName);
      } else {
        await _ensureAncestorsFor(tagName, markDirty: true);
      }

      var tag = await (select(
        tagsTable,
      )..where((t) => t.name.equals(tagName))).getSingleOrNull();

      if (tag == null) {
        final newTagId = TagParser.deterministicTagId(tagName);
        final now = DateTime.now();
        await into(tagsTable).insert(
          TagsTableCompanion.insert(
            id: newTagId,
            name: tagName,
            createdAt: Value(now),
            updatedAt: Value(now),
            isPinned: const Value(false),
            pinnedOrder: const Value(0),
            isDirty: Value(!isSyncIngestion),
          ),
        );
        tag = TagEntity(
          id: newTagId,
          name: tagName,
          isPinned: false,
          pinnedOrder: 0,
          createdAt: now,
          updatedAt: now,
          isDirty: !isSyncIngestion,
          serverRevision: 0,
          isDeleted: false,
        );
      }

      await into(noteTagsTable).insertOnConflictUpdate(
        NoteTagsTableCompanion.insert(
          noteId: noteId,
          tagId: tag.id,
          isPinned: Value(pinnedNames.contains(tagName)),
        ),
      );
    }
  }

  Future<void> _cleanupOrphanedTags() async {
    final orphanedTagsQuery = selectOnly(tagsTable)
      ..addColumns([tagsTable.id, tagsTable.name])
      ..where(
        notExistsQuery(
          selectOnly(noteTagsTable)
            ..addColumns([noteTagsTable.tagId])
            ..where(noteTagsTable.tagId.equalsExp(tagsTable.id)),
        ),
      );

    final orphanedTagRows = await orphanedTagsQuery.get();
    if (orphanedTagRows.isEmpty) return;

    // Ancestor tags are meaningful even without direct note assignments: they
    // provide the hierarchy for descendant tags. Never delete a tag that is an
    // ancestor of any other live tag, including implicit legacy ancestors.
    final liveTags = await (select(
      tagsTable,
    )..where((t) => t.isDeleted.equals(false))).get();
    final namesWithChildren = <String>{};
    for (final tag in liveTags) {
      final path = TagPath.tryParse(tag.name);
      if (path != null) namesWithChildren.addAll(path.ancestorValues);
    }

    final orphanedIds = <String>[];
    for (final row in orphanedTagRows) {
      final id = row.read(tagsTable.id);
      final name = row.read(tagsTable.name);
      if (id == null || name == null) continue;
      if (namesWithChildren.contains(name)) continue;
      orphanedIds.add(id);
    }

    if (orphanedIds.isNotEmpty) {
      await (delete(tagsTable)..where((t) => t.id.isIn(orphanedIds))).go();
    }
  }

  // ==========================================
  // ATTACHMENT OPERATIONS & QUERIES
  // ==========================================

  /// Inserts or updates an attachment record
  Future<void> saveAttachment({
    required String id,
    String? noteId,
    String fileName = 'attachment',
    String kind = 'image',
    required DateTime createdAt,
    required DateTime updatedAt,
    String mimeType = 'image/png',
    int byteSize = 0,
    int? width,
    int? height,
    String sha256 = '',
    int encryptionKeyVersion = 1,
    bool isDirty = true,
    bool isDeleted = false,
    DateTime? deletedAt,
    int serverRevision = 0,
    DateTime? syncedAt,
    String uploadState = 'local_only',
    String? cloudPublicId,
    String? cloudUrl,
    String? localPath,
    String ocrState = 'not_requested',
    String ocrLanguage = 'en',
  }) async {
    await into(attachmentsTable).insertOnConflictUpdate(
      AttachmentsTableCompanion.insert(
        id: id,
        noteId: Value(noteId),
        fileName: Value(fileName),
        kind: Value(kind),
        createdAt: createdAt,
        updatedAt: updatedAt,
        mimeType: Value(mimeType),
        byteSize: Value(byteSize),
        width: Value(width),
        height: Value(height),
        sha256: Value(sha256),
        encryptionKeyVersion: Value(encryptionKeyVersion),
        isDirty: Value(isDirty),
        isDeleted: Value(isDeleted),
        deletedAt: Value(deletedAt),
        serverRevision: Value(serverRevision),
        syncedAt: Value(syncedAt),
        uploadState: Value(uploadState),
        cloudPublicId: Value(cloudPublicId),
        cloudUrl: Value(cloudUrl),
        localPath: Value(localPath),
        ocrState: Value(ocrState),
        ocrLanguage: Value(ocrLanguage),
      ),
    );
  }

  /// Updates the user-visible filename of an attachment (preserves bytes and hash)
  Future<void> updateAttachmentFileName(String id, String fileName) async {
    await (update(attachmentsTable)..where((a) => a.id.equals(id))).write(
      AttachmentsTableCompanion(
        fileName: Value(fileName),
        isDirty: const Value(true),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  /// Updates the note association of an attachment
  Future<void> updateAttachmentNoteId(String id, String? noteId) async {
    await (update(attachmentsTable)..where((a) => a.id.equals(id))).write(
      AttachmentsTableCompanion(
        noteId: Value(noteId),
        isDirty: const Value(true),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  /// Update OCR status of an attachment
  Future<void> updateAttachmentOcrState(
    String id,
    String ocrState, {
    String? ocrLanguage,
  }) async {
    await (update(attachmentsTable)..where((a) => a.id.equals(id))).write(
      AttachmentsTableCompanion(
        ocrState: Value(ocrState),
        ocrLanguage: ocrLanguage != null
            ? Value(ocrLanguage)
            : const Value.absent(),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  /// Get all active non-deleted attachments
  Future<List<AttachmentEntity>> getActiveAttachments() async {
    return (select(
      attachmentsTable,
    )..where((a) => a.isDeleted.equals(false))).get();
  }

  /// Get a single attachment by ID
  Future<AttachmentEntity?> getAttachment(String id) async {
    return (select(
      attachmentsTable,
    )..where((a) => a.id.equals(id))).getSingleOrNull();
  }

  /// Get all active attachments for a note
  Future<List<AttachmentEntity>> getAttachmentsForNote(String noteId) async {
    return (select(attachmentsTable)..where(
          (a) =>
              a.noteId.equals(noteId) &
              a.isDeleted.equals(false) &
              a.kind.isNotValue('linkPreview'),
        ))
        .get();
  }

  /// Watch active attachments for a note
  Stream<List<AttachmentEntity>> watchAttachmentsForNote(String noteId) {
    return (select(attachmentsTable)..where(
          (a) =>
              a.noteId.equals(noteId) &
              a.isDeleted.equals(false) &
              a.kind.isNotValue('linkPreview'),
        ))
        .watch();
  }

  /// Get all dirty attachments requiring sync
  Future<List<AttachmentEntity>> getDirtyAttachments() async {
    return (select(
      attachmentsTable,
    )..where((a) => a.isDirty.equals(true))).get();
  }

  /// Get all attachments pending Cloudinary upload
  Future<List<AttachmentEntity>> getPendingUploadAttachments() async {
    return (select(attachmentsTable)..where(
          (a) =>
              a.isDeleted.equals(false) &
              (a.uploadState.isNotValue('synced') | a.isDirty.equals(true)),
        ))
        .get();
  }

  /// Mark attachment as synced with remote server revision
  Future<void> markAttachmentSynced({
    required String id,
    required int serverRevision,
    required DateTime syncedAt,
    String? cloudPublicId,
    String? cloudUrl,
  }) async {
    await (update(attachmentsTable)..where((a) => a.id.equals(id))).write(
      AttachmentsTableCompanion(
        serverRevision: Value(serverRevision),
        isDirty: const Value(false),
        syncedAt: Value(syncedAt),
        uploadState: const Value('synced'),
        cloudPublicId: cloudPublicId != null
            ? Value(cloudPublicId)
            : const Value.absent(),
        cloudUrl: cloudUrl != null ? Value(cloudUrl) : const Value.absent(),
      ),
    );
  }

  /// Update upload status of attachment
  Future<void> updateAttachmentUploadState(
    String id,
    String state, {
    String? cloudPublicId,
    String? cloudUrl,
    String? localPath,
  }) async {
    await (update(attachmentsTable)..where((a) => a.id.equals(id))).write(
      AttachmentsTableCompanion(
        uploadState: Value(state),
        cloudPublicId: cloudPublicId != null
            ? Value(cloudPublicId)
            : const Value.absent(),
        cloudUrl: cloudUrl != null ? Value(cloudUrl) : const Value.absent(),
        localPath: localPath != null ? Value(localPath) : const Value.absent(),
        isDirty: const Value(true),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  /// Soft-delete (tombstone) or permanently delete an attachment
  Future<void> deleteAttachment(String id, {bool enqueueSync = true}) async {
    await transaction(() async {
      await (update(attachmentsTable)..where((a) => a.id.equals(id))).write(
        AttachmentsTableCompanion(
          isDeleted: const Value(true),
          deletedAt: Value(DateTime.now()),
          isDirty: const Value(true),
          updatedAt: Value(DateTime.now()),
        ),
      );
      if (enqueueSync) {
        await enqueueSyncOperation(id, 'attachment_delete');
      }
    });
  }

  /// Get all attachments (including tombstones) for backup
  Future<List<AttachmentEntity>> getAllAttachments() async {
    return select(attachmentsTable).get();
  }

  /// Save an attachment variant record
  Future<void> saveAttachmentVariant({
    required String id,
    required String attachmentId,
    required String variantType,
    int byteSize = 0,
    int? width,
    int? height,
    String? localPath,
    String? cloudPublicId,
    String? cloudUrl,
    required DateTime createdAt,
  }) async {
    await into(attachmentVariantsTable).insertOnConflictUpdate(
      AttachmentVariantsTableCompanion.insert(
        id: id,
        attachmentId: attachmentId,
        variantType: variantType,
        byteSize: Value(byteSize),
        width: Value(width),
        height: Value(height),
        localPath: Value(localPath),
        cloudPublicId: Value(cloudPublicId),
        cloudUrl: Value(cloudUrl),
        createdAt: createdAt,
      ),
    );
  }

  /// Get variants for an attachment
  Future<List<AttachmentVariantEntity>> getVariantsForAttachment(
    String attachmentId,
  ) async {
    return (select(
      attachmentVariantsTable,
    )..where((v) => v.attachmentId.equals(attachmentId))).get();
  }

  // ==========================================
  // NOTE VERSION OPERATIONS & STREAM QUERIES
  // ==========================================

  /// Save or update a note version snapshot
  Future<void> saveNoteVersion({
    required String id,
    required String noteId,
    required int versionNumber,
    String title = '',
    String content = '',
    String tagsJson = '[]',
    required DateTime createdAt,
    int charCount = 0,
    int wordCount = 0,
    String? deltaSummary,
    int serverRevision = 0,
    bool isDirty = true,
    DateTime? syncedAt,
    int? baseRevision,
    int? localParentRevision,
    int? remoteParentRevision,
    String? mergeType,
    String? resolutionSummary,
  }) async {
    await into(noteVersionsTable).insertOnConflictUpdate(
      NoteVersionsTableCompanion.insert(
        id: id,
        noteId: noteId,
        versionNumber: versionNumber,
        title: Value(title),
        content: Value(content),
        tagsJson: Value(tagsJson),
        createdAt: createdAt,
        charCount: Value(charCount),
        wordCount: Value(wordCount),
        deltaSummary: Value(deltaSummary),
        serverRevision: Value(serverRevision),
        isDirty: Value(isDirty),
        syncedAt: Value(syncedAt),
        baseRevision: Value(baseRevision),
        localParentRevision: Value(localParentRevision),
        remoteParentRevision: Value(remoteParentRevision),
        mergeType: Value(mergeType),
        resolutionSummary: Value(resolutionSummary),
      ),
    );
  }

  /// Get note versions for a note sorted newest first
  Future<List<NoteVersionEntity>> getNoteVersions(
    String noteId, {
    int limit = 50,
  }) async {
    return (select(noteVersionsTable)
          ..where((v) => v.noteId.equals(noteId))
          ..orderBy([(v) => OrderingTerm.desc(v.versionNumber)])
          ..limit(limit))
        .get();
  }

  /// Watch note versions for a note sorted newest first
  Stream<List<NoteVersionEntity>> watchNoteVersions(
    String noteId, {
    int limit = 50,
  }) {
    return (select(noteVersionsTable)
          ..where((v) => v.noteId.equals(noteId))
          ..orderBy([(v) => OrderingTerm.desc(v.versionNumber)])
          ..limit(limit))
        .watch();
  }

  /// Get the latest version for a note
  Future<NoteVersionEntity?> getLatestNoteVersion(String noteId) async {
    return (select(noteVersionsTable)
          ..where((v) => v.noteId.equals(noteId))
          ..orderBy([(v) => OrderingTerm.desc(v.versionNumber)])
          ..limit(1))
        .getSingleOrNull();
  }

  /// Calculates next version number for a note
  Future<int> getNextVersionNumber(String noteId) async {
    final latest = await getLatestNoteVersion(noteId);
    return (latest?.versionNumber ?? 0) + 1;
  }

  /// Prune old versions exceeding maxKeep limit
  Future<void> pruneOldNoteVersions(String noteId, {int maxKeep = 50}) async {
    final versions = await getNoteVersions(noteId, limit: 200);
    if (versions.length > maxKeep) {
      final toDelete = versions.sublist(maxKeep);
      final idsToDelete = toDelete.map((v) => v.id).toList();
      await (delete(
        noteVersionsTable,
      )..where((v) => v.id.isIn(idsToDelete))).go();
    }
  }

  /// Delete all versions for a note
  Future<void> deleteNoteVersions(String noteId) async {
    await (delete(
      noteVersionsTable,
    )..where((v) => v.noteId.equals(noteId))).go();
  }

  /// Get dirty versions pending sync
  Future<List<NoteVersionEntity>> getDirtyNoteVersions() async {
    return (select(
      noteVersionsTable,
    )..where((v) => v.isDirty.equals(true))).get();
  }

  /// Mark a note version as synced
  Future<void> markNoteVersionSynced({
    required String id,
    required int revision,
    required DateTime syncedAt,
  }) async {
    await (update(noteVersionsTable)..where((v) => v.id.equals(id))).write(
      NoteVersionsTableCompanion(
        serverRevision: Value(revision),
        isDirty: const Value(false),
        syncedAt: Value(syncedAt),
      ),
    );
  }

  // ==========================================
  // SYNC CONFLICT OPERATIONS & STREAM QUERIES
  // ==========================================

  /// Save or update a sync conflict record
  Future<void> saveConflict({
    required String id,
    required String noteId,
    int baseRevision = 0,
    int localRevision = 0,
    int remoteRevision = 0,
    String conflictType = 'content',
    String state = 'detected',
    required DateTime createdAt,
    DateTime? resolvedAt,
    int? resolutionRevision,
    String? resolutionType,
    String dataJson = '{}',
  }) async {
    await into(syncConflictsTable).insertOnConflictUpdate(
      SyncConflictsTableCompanion.insert(
        id: id,
        noteId: noteId,
        baseRevision: Value(baseRevision),
        localRevision: Value(localRevision),
        remoteRevision: Value(remoteRevision),
        conflictType: Value(conflictType),
        state: Value(state),
        createdAt: createdAt,
        resolvedAt: Value(resolvedAt),
        resolutionRevision: Value(resolutionRevision),
        resolutionType: Value(resolutionType),
        dataJson: Value(dataJson),
      ),
    );
  }

  /// Get all active/pending conflicts requiring manual resolution
  Future<List<SyncConflictEntity>> getPendingConflicts() async {
    return (select(syncConflictsTable)
          ..where(
            (c) =>
                c.state.isNotValue('resolved') &
                c.state.isNotValue('autoMerged'),
          )
          ..orderBy([(c) => OrderingTerm.desc(c.createdAt)]))
        .get();
  }

  /// Watch active/pending conflicts requiring manual resolution
  Stream<List<SyncConflictEntity>> watchPendingConflicts() {
    return (select(syncConflictsTable)
          ..where(
            (c) =>
                c.state.isNotValue('resolved') &
                c.state.isNotValue('autoMerged'),
          )
          ..orderBy([(c) => OrderingTerm.desc(c.createdAt)]))
        .watch();
  }

  /// Watch count of pending conflicts
  Stream<int> watchPendingConflictsCount() {
    final countExp = syncConflictsTable.id.count();
    final query = selectOnly(syncConflictsTable)
      ..where(
        syncConflictsTable.state.isNotValue('resolved') &
            syncConflictsTable.state.isNotValue('autoMerged'),
      )
      ..addColumns([countExp]);

    return query.watchSingle().map((row) => row.read(countExp) ?? 0);
  }

  /// Get pending conflict count (Future)
  Future<int> getPendingConflictsCount() async {
    final countExp = syncConflictsTable.id.count();
    final query = selectOnly(syncConflictsTable)
      ..where(
        syncConflictsTable.state.isNotValue('resolved') &
            syncConflictsTable.state.isNotValue('autoMerged'),
      )
      ..addColumns([countExp]);

    final row = await query.getSingle();
    return row.read(countExp) ?? 0;
  }

  /// Get single conflict by ID
  Future<SyncConflictEntity?> getConflict(String id) async {
    return (select(
      syncConflictsTable,
    )..where((c) => c.id.equals(id))).getSingleOrNull();
  }

  /// Get most recent unresolved conflict for a note
  Future<SyncConflictEntity?> getConflictForNote(String noteId) async {
    return (select(syncConflictsTable)
          ..where(
            (c) =>
                c.noteId.equals(noteId) &
                c.state.isNotValue('resolved') &
                c.state.isNotValue('autoMerged'),
          )
          ..orderBy([(c) => OrderingTerm.desc(c.createdAt)])
          ..limit(1))
        .getSingleOrNull();
  }

  /// Mark conflict resolved
  Future<void> markConflictResolved(
    String id, {
    required int resolutionRevision,
    required String resolutionType,
  }) async {
    await (update(syncConflictsTable)..where((c) => c.id.equals(id))).write(
      SyncConflictsTableCompanion(
        state: const Value('resolved'),
        resolvedAt: Value(DateTime.now()),
        resolutionRevision: Value(resolutionRevision),
        resolutionType: Value(resolutionType),
      ),
    );
  }

  /// Delete conflict record
  Future<void> deleteConflict(String id) async {
    await (delete(syncConflictsTable)..where((c) => c.id.equals(id))).go();
  }

  /// Delete all conflicts for a note
  Future<void> deleteConflictsForNote(String noteId) async {
    await (delete(
      syncConflictsTable,
    )..where((c) => c.noteId.equals(noteId))).go();
  }

  // ==========================================
  // DOCUMENT OPERATIONS & STREAM QUERIES
  // ==========================================

  /// Save or update a scanned document metadata record
  Future<void> saveDocument({
    required String id,
    String? noteId,
    String title = 'Scanned Document',
    String source = 'scanner',
    required DateTime createdAt,
    required DateTime updatedAt,
    String mimeType = 'application/pdf',
    int byteSize = 0,
    int pageCount = 1,
    String sha256 = '',
    int encryptionKeyVersion = 1,
    bool isDirty = true,
    bool isDeleted = false,
    DateTime? deletedAt,
    int serverRevision = 0,
    DateTime? syncedAt,
    String uploadState = 'local_only',
    String? cloudPublicId,
    String? cloudUrl,
    String? localPath,
    String? thumbnailPath,
    String ocrState = 'not_requested',
    String ocrLanguage = 'en',
  }) async {
    await into(documentsTable).insertOnConflictUpdate(
      DocumentsTableCompanion.insert(
        id: id,
        noteId: Value(noteId),
        title: Value(title),
        source: Value(source),
        createdAt: createdAt,
        updatedAt: updatedAt,
        mimeType: Value(mimeType),
        byteSize: Value(byteSize),
        pageCount: Value(pageCount),
        sha256: Value(sha256),
        encryptionKeyVersion: Value(encryptionKeyVersion),
        isDirty: Value(isDirty),
        isDeleted: Value(isDeleted),
        deletedAt: Value(deletedAt),
        serverRevision: Value(serverRevision),
        syncedAt: Value(syncedAt),
        uploadState: Value(uploadState),
        cloudPublicId: Value(cloudPublicId),
        cloudUrl: Value(cloudUrl),
        localPath: Value(localPath),
        thumbnailPath: Value(thumbnailPath),
        ocrState: Value(ocrState),
        ocrLanguage: Value(ocrLanguage),
      ),
    );
  }

  /// Get a single document by ID
  Future<DocumentEntity?> getDocument(String id) async {
    return (select(
      documentsTable,
    )..where((d) => d.id.equals(id))).getSingleOrNull();
  }

  /// Watch a single document by ID
  Stream<DocumentEntity?> watchDocument(String id) {
    return (select(
      documentsTable,
    )..where((d) => d.id.equals(id))).watchSingleOrNull();
  }

  /// Get all active documents for a note
  Future<List<DocumentEntity>> getDocumentsForNote(String noteId) async {
    return (select(
      documentsTable,
    )..where((d) => d.noteId.equals(noteId) & d.isDeleted.equals(false))).get();
  }

  /// Watch active documents for a note
  Stream<List<DocumentEntity>> watchDocumentsForNote(String noteId) {
    return (select(documentsTable)
          ..where((d) => d.noteId.equals(noteId) & d.isDeleted.equals(false)))
        .watch();
  }

  /// Get all dirty documents requiring sync
  Future<List<DocumentEntity>> getDirtyDocuments() async {
    return (select(documentsTable)..where((d) => d.isDirty.equals(true))).get();
  }

  /// Get all documents pending Cloudinary upload
  Future<List<DocumentEntity>> getPendingUploadDocuments() async {
    return (select(documentsTable)..where(
          (d) =>
              d.isDeleted.equals(false) &
              (d.uploadState.isNotValue('synced') | d.isDirty.equals(true)),
        ))
        .get();
  }

  /// Mark document as synced with remote server revision
  Future<void> markDocumentSynced({
    required String id,
    required int serverRevision,
    required DateTime syncedAt,
    String? cloudPublicId,
    String? cloudUrl,
  }) async {
    await (update(documentsTable)..where((d) => d.id.equals(id))).write(
      DocumentsTableCompanion(
        serverRevision: Value(serverRevision),
        isDirty: const Value(false),
        syncedAt: Value(syncedAt),
        uploadState: const Value('synced'),
        cloudPublicId: cloudPublicId != null
            ? Value(cloudPublicId)
            : const Value.absent(),
        cloudUrl: cloudUrl != null ? Value(cloudUrl) : const Value.absent(),
      ),
    );
  }

  /// Update upload status and paths of document
  Future<void> updateDocumentUploadState(
    String id,
    String state, {
    String? cloudPublicId,
    String? cloudUrl,
    String? localPath,
    String? thumbnailPath,
  }) async {
    await (update(documentsTable)..where((d) => d.id.equals(id))).write(
      DocumentsTableCompanion(
        uploadState: Value(state),
        cloudPublicId: cloudPublicId != null
            ? Value(cloudPublicId)
            : const Value.absent(),
        cloudUrl: cloudUrl != null ? Value(cloudUrl) : const Value.absent(),
        localPath: localPath != null ? Value(localPath) : const Value.absent(),
        thumbnailPath: thumbnailPath != null
            ? Value(thumbnailPath)
            : const Value.absent(),
        isDirty: const Value(true),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  /// Update the title of a document
  Future<void> updateDocumentTitle(String id, String newTitle) async {
    await (update(documentsTable)..where((d) => d.id.equals(id))).write(
      DocumentsTableCompanion(
        title: Value(newTitle),
        isDirty: const Value(true),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  /// Update OCR state of a document
  Future<void> updateDocumentOcrState(
    String id,
    String ocrState, {
    String? ocrLanguage,
  }) async {
    await (update(documentsTable)..where((d) => d.id.equals(id))).write(
      DocumentsTableCompanion(
        ocrState: Value(ocrState),
        ocrLanguage: ocrLanguage != null
            ? Value(ocrLanguage)
            : const Value.absent(),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  /// Get documents queued or in-progress for OCR
  Future<List<DocumentEntity>> getDocumentsPendingOcr() async {
    return (select(documentsTable)..where(
          (d) =>
              d.isDeleted.equals(false) &
              (d.ocrState.equals('queued') | d.ocrState.equals('processing')),
        ))
        .get();
  }

  /// Soft-delete (tombstone) a document and enqueue sync operation
  Future<void> deleteDocument(String id, {bool enqueueSync = true}) async {
    await transaction(() async {
      await (update(documentsTable)..where((d) => d.id.equals(id))).write(
        DocumentsTableCompanion(
          isDeleted: const Value(true),
          deletedAt: Value(DateTime.now()),
          isDirty: const Value(true),
          updatedAt: Value(DateTime.now()),
        ),
      );
      if (enqueueSync) {
        await enqueueSyncOperation(id, 'document_delete');
      }
    });
  }

  /// Get all active (non-deleted) documents
  Future<List<DocumentEntity>> getActiveDocuments() async {
    return (select(
      documentsTable,
    )..where((d) => d.isDeleted.equals(false))).get();
  }

  /// Watch all active (non-deleted) documents
  Stream<List<DocumentEntity>> watchActiveDocuments() {
    return (select(
      documentsTable,
    )..where((d) => d.isDeleted.equals(false))).watch();
  }

  /// Get all documents (including tombstones) for backup
  Future<List<DocumentEntity>> getAllDocuments() async {
    return select(documentsTable).get();
  }

  // ==========================================
  // DOCUMENT OCR OPERATIONS & QUERIES
  // ==========================================

  /// Save or update a single page OCR encrypted payload
  Future<void> saveDocumentOcrPage({
    required String documentId,
    required int pageNumber,
    required String encryptedPayload,
    int ocrSchemaVersion = 1,
    String ocrEngine = 'quietpaper_ocr_v1',
    String ocrEngineVersion = '1.0.0',
    String language = 'en',
    required DateTime processedAt,
    int revision = 0,
    int baseRevision = 0,
    bool isDirty = true,
    bool isDeleted = false,
    DateTime? updatedAt,
  }) async {
    final now = updatedAt ?? DateTime.now();
    await into(documentOcrPagesTable).insertOnConflictUpdate(
      DocumentOcrPagesTableCompanion.insert(
        documentId: documentId,
        pageNumber: pageNumber,
        encryptedPayload: encryptedPayload,
        ocrSchemaVersion: Value(ocrSchemaVersion),
        ocrEngine: Value(ocrEngine),
        ocrEngineVersion: Value(ocrEngineVersion),
        language: Value(language),
        processedAt: processedAt,
        revision: Value(revision),
        baseRevision: Value(baseRevision),
        isDirty: Value(isDirty),
        isDeleted: Value(isDeleted),
        updatedAt: Value(now),
      ),
    );
  }

  /// All document OCR page rows awaiting push to the backend
  Future<List<DocumentOcrPageEntity>> getDirtyDocumentOcrPages() async {
    return (select(
      documentOcrPagesTable,
    )..where((p) => p.isDirty.equals(true))).get();
  }

  /// Mark a document OCR page synced at [revision] and clear its dirty flag
  Future<void> markDocumentOcrPageSynced({
    required String documentId,
    required int pageNumber,
    required int revision,
  }) async {
    await (update(documentOcrPagesTable)..where(
          (p) =>
              p.documentId.equals(documentId) & p.pageNumber.equals(pageNumber),
        ))
        .write(
          DocumentOcrPagesTableCompanion(
            revision: Value(revision),
            baseRevision: Value(revision),
            isDirty: const Value(false),
          ),
        );
  }

  /// Get all OCR page records for a document ordered by page number
  Future<List<DocumentOcrPageEntity>> getDocumentOcrPages(
    String documentId,
  ) async {
    return (select(documentOcrPagesTable)
          ..where((p) => p.documentId.equals(documentId))
          ..orderBy([(p) => OrderingTerm.asc(p.pageNumber)]))
        .get();
  }

  /// Get a single OCR page record for a document by page number
  Future<DocumentOcrPageEntity?> getDocumentOcrPage(
    String documentId,
    int pageNumber,
  ) async {
    return (select(documentOcrPagesTable)..where(
          (p) =>
              p.documentId.equals(documentId) & p.pageNumber.equals(pageNumber),
        ))
        .getSingleOrNull();
  }

  /// Get total count of OCR pages for a document
  Future<int> getDocumentOcrPageCount(String documentId) async {
    final countExp = documentOcrPagesTable.pageNumber.count();
    final query = selectOnly(documentOcrPagesTable)
      ..addColumns([countExp])
      ..where(documentOcrPagesTable.documentId.equals(documentId));
    final result = await query.map((row) => row.read(countExp)).getSingle();
    return result ?? 0;
  }

  /// Get lightweight OCR metadata summary for a document without loading encrypted payloads
  Future<OcrDocumentMetadata?> getDocumentOcrMetadata(String documentId) async {
    final rows =
        await (select(documentOcrPagesTable)
              ..where((p) => p.documentId.equals(documentId))
              ..orderBy([(p) => OrderingTerm.asc(p.pageNumber)]))
            .get();

    if (rows.isEmpty) return null;

    final first = rows.first;
    return OcrDocumentMetadata(
      documentId: documentId,
      pageCount: rows.length,
      language: OcrLanguage.fromCode(first.language),
      engine: first.ocrEngine,
      engineVersion: first.ocrEngineVersion,
      schemaVersion: first.ocrSchemaVersion,
      processedAt: first.processedAt,
      pageNumbers: rows.map((r) => r.pageNumber).toList(),
    );
  }

  /// Watch all OCR page records for a document ordered by page number
  Stream<List<DocumentOcrPageEntity>> watchDocumentOcrPages(String documentId) {
    return (select(documentOcrPagesTable)
          ..where((p) => p.documentId.equals(documentId))
          ..orderBy([(p) => OrderingTerm.asc(p.pageNumber)]))
        .watch();
  }

  /// Delete OCR pages for a document
  Future<void> deleteDocumentOcrPages(String documentId) async {
    await (delete(
      documentOcrPagesTable,
    )..where((p) => p.documentId.equals(documentId))).go();
  }

  /// Get all OCR pages across all documents (for full backup)
  Future<List<DocumentOcrPageEntity>> getAllDocumentOcrPages() async {
    return select(documentOcrPagesTable).get();
  }

  // ==========================================
  // DOCUMENT ANNOTATION OPERATIONS & QUERIES
  // ==========================================

  /// Save or update the encrypted annotation payload for a single page.
  Future<void> saveDocumentAnnotationPage({
    required String documentId,
    required int pageNumber,
    required String encryptedPayload,
    int annotationCount = 0,
    int revision = 0,
    bool isDirty = true,
    required DateTime updatedAt,
  }) async {
    await into(documentAnnotationsTable).insertOnConflictUpdate(
      DocumentAnnotationsTableCompanion.insert(
        documentId: documentId,
        pageNumber: pageNumber,
        encryptedPayload: encryptedPayload,
        annotationCount: Value(annotationCount),
        revision: Value(revision),
        isDirty: Value(isDirty),
        updatedAt: updatedAt,
      ),
    );
  }

  /// Get all annotation page rows for a document ordered by page number.
  Future<List<DocumentAnnotationEntity>> getDocumentAnnotationPages(
    String documentId,
  ) async {
    return (select(documentAnnotationsTable)
          ..where((p) => p.documentId.equals(documentId))
          ..orderBy([(p) => OrderingTerm.asc(p.pageNumber)]))
        .get();
  }

  /// Get a single annotation page row for a document by page number.
  Future<DocumentAnnotationEntity?> getDocumentAnnotationPage(
    String documentId,
    int pageNumber,
  ) async {
    return (select(documentAnnotationsTable)..where(
          (p) =>
              p.documentId.equals(documentId) & p.pageNumber.equals(pageNumber),
        ))
        .getSingleOrNull();
  }

  /// Watch all annotation page rows for a document (badge counts).
  Stream<List<DocumentAnnotationEntity>> watchDocumentAnnotationPages(
    String documentId,
  ) {
    return (select(documentAnnotationsTable)
          ..where((p) => p.documentId.equals(documentId))
          ..orderBy([(p) => OrderingTerm.asc(p.pageNumber)]))
        .watch();
  }

  /// All annotation rows awaiting push to the backend (sync §9).
  Future<List<DocumentAnnotationEntity>> getDirtyDocumentAnnotations() async {
    return (select(
      documentAnnotationsTable,
    )..where((p) => p.isDirty.equals(true))).get();
  }

  /// Mark an annotation page synced at [revision] and clear its dirty flag.
  Future<void> markDocumentAnnotationsSynced({
    required String documentId,
    required int pageNumber,
    required int revision,
  }) async {
    await (update(documentAnnotationsTable)..where(
          (p) =>
              p.documentId.equals(documentId) & p.pageNumber.equals(pageNumber),
        ))
        .write(
          DocumentAnnotationsTableCompanion(
            revision: Value(revision),
            isDirty: const Value(false),
          ),
        );
  }

  /// Delete all annotation pages for a document.
  Future<void> deleteDocumentAnnotations(String documentId) async {
    await (delete(
      documentAnnotationsTable,
    )..where((p) => p.documentId.equals(documentId))).go();
  }

  /// Get all annotation pages across all documents (for full backup).
  Future<List<DocumentAnnotationEntity>> getAllDocumentAnnotations() async {
    return select(documentAnnotationsTable).get();
  }

  // ==========================================
  // ATTACHMENT OCR OPERATIONS & QUERIES
  // ==========================================

  /// Save or update an attachment OCR page encrypted payload
  Future<void> saveAttachmentOcrPage({
    required String attachmentId,
    int pageNumber = 1,
    required String encryptedPayload,
    int ocrSchemaVersion = 1,
    String ocrEngine = 'quietpaper_ocr_v1',
    String ocrEngineVersion = '1.0.0',
    String language = 'en',
    required DateTime processedAt,
    int revision = 0,
    int baseRevision = 0,
    bool isDirty = true,
    bool isDeleted = false,
    DateTime? updatedAt,
  }) async {
    final now = updatedAt ?? DateTime.now();
    await into(attachmentOcrPagesTable).insertOnConflictUpdate(
      AttachmentOcrPagesTableCompanion.insert(
        attachmentId: attachmentId,
        pageNumber: Value(pageNumber),
        encryptedPayload: encryptedPayload,
        ocrSchemaVersion: Value(ocrSchemaVersion),
        ocrEngine: Value(ocrEngine),
        ocrEngineVersion: Value(ocrEngineVersion),
        language: Value(language),
        processedAt: processedAt,
        revision: Value(revision),
        baseRevision: Value(baseRevision),
        isDirty: Value(isDirty),
        isDeleted: Value(isDeleted),
        updatedAt: Value(now),
      ),
    );
  }

  /// All attachment OCR page rows awaiting push to the backend
  Future<List<AttachmentOcrPageEntity>> getDirtyAttachmentOcrPages() async {
    return (select(
      attachmentOcrPagesTable,
    )..where((p) => p.isDirty.equals(true))).get();
  }

  /// Mark an attachment OCR page synced at [revision] and clear its dirty flag
  Future<void> markAttachmentOcrPageSynced({
    required String attachmentId,
    required int pageNumber,
    required int revision,
  }) async {
    await (update(attachmentOcrPagesTable)..where(
          (p) =>
              p.attachmentId.equals(attachmentId) &
              p.pageNumber.equals(pageNumber),
        ))
        .write(
          AttachmentOcrPagesTableCompanion(
            revision: Value(revision),
            baseRevision: Value(revision),
            isDirty: const Value(false),
          ),
        );
  }

  /// Get all OCR page records for an attachment ordered by page number
  Future<List<AttachmentOcrPageEntity>> getAttachmentOcrPages(
    String attachmentId,
  ) async {
    return (select(attachmentOcrPagesTable)
          ..where((p) => p.attachmentId.equals(attachmentId))
          ..orderBy([(p) => OrderingTerm.asc(p.pageNumber)]))
        .get();
  }

  /// Get a single OCR page record for an attachment by page number
  Future<AttachmentOcrPageEntity?> getAttachmentOcrPage(
    String attachmentId,
    int pageNumber,
  ) async {
    return (select(attachmentOcrPagesTable)..where(
          (p) =>
              p.attachmentId.equals(attachmentId) &
              p.pageNumber.equals(pageNumber),
        ))
        .getSingleOrNull();
  }

  /// Watch all OCR page records for an attachment ordered by page number
  Stream<List<AttachmentOcrPageEntity>> watchAttachmentOcrPages(
    String attachmentId,
  ) {
    return (select(attachmentOcrPagesTable)
          ..where((p) => p.attachmentId.equals(attachmentId))
          ..orderBy([(p) => OrderingTerm.asc(p.pageNumber)]))
        .watch();
  }

  /// Delete OCR pages for an attachment
  Future<void> deleteAttachmentOcrPages(String attachmentId) async {
    await (delete(
      attachmentOcrPagesTable,
    )..where((p) => p.attachmentId.equals(attachmentId))).go();
  }

  /// Get all OCR pages across all attachments (for full search/backup)
  Future<List<AttachmentOcrPageEntity>> getAllAttachmentOcrPages() async {
    return select(attachmentOcrPagesTable).get();
  }

  // ==========================================
  // NOTE LINK OPERATIONS & STREAM QUERIES
  // ==========================================

  /// Synchronizes derived internal note links from [content] for [sourceNoteId].
  Future<void> _syncNoteLinks(String sourceNoteId, String content) async {
    await (delete(
      noteLinksTable,
    )..where((nl) => nl.sourceNoteId.equals(sourceNoteId))).go();

    final parsedLinks = NoteLinkExtractor.extractLinks(content);
    if (parsedLinks.isEmpty) return;

    final companions = parsedLinks.map((link) {
      return NoteLinksTableCompanion.insert(
        id: const Uuid().v4(),
        sourceNoteId: sourceNoteId,
        targetNoteId: link.targetNoteId,
        displayText: link.displayText,
        sourceOffset: link.sourceOffset,
        createdAt: Value(DateTime.now()),
        updatedAt: Value(DateTime.now()),
      );
    }).toList();

    await batch((b) {
      b.insertAll(noteLinksTable, companions);
    });
  }

  /// Rebuilds the entire note_links table from active notes' Markdown bodies.
  Future<void> rebuildNoteLinkIndex() async {
    await transaction(() async {
      await delete(noteLinksTable).go();
      final allNotes = await (select(
        notesTable,
      )..where((n) => n.isTrashed.equals(false))).get();
      for (final note in allNotes) {
        final parsedLinks = NoteLinkExtractor.extractLinks(note.content);
        if (parsedLinks.isNotEmpty) {
          final companions = parsedLinks.map((link) {
            return NoteLinksTableCompanion.insert(
              id: const Uuid().v4(),
              sourceNoteId: note.id,
              targetNoteId: link.targetNoteId,
              displayText: link.displayText,
              sourceOffset: link.sourceOffset,
              createdAt: Value(DateTime.now()),
              updatedAt: Value(DateTime.now()),
            );
          }).toList();
          await batch((b) {
            b.insertAll(noteLinksTable, companions);
          });
        }
      }
    });
  }

  /// Fetches backlinks pointing to [targetNoteId], separating active notes from trashed notes.
  Future<BacklinkQueryResult> getBacklinksForNote(String targetNoteId) async {
    final links = await (select(
      noteLinksTable,
    )..where((nl) => nl.targetNoteId.equals(targetNoteId))).get();
    if (links.isEmpty) return BacklinkQueryResult.empty;

    final linkCountsBySource = <String, int>{};
    for (final link in links) {
      linkCountsBySource[link.sourceNoteId] =
          (linkCountsBySource[link.sourceNoteId] ?? 0) + 1;
    }

    final sourceIds = linkCountsBySource.keys.toList();
    final allSourceNotes =
        await (select(notesTable)
              ..where((n) => n.id.isIn(sourceIds))
              ..orderBy([
                (n) => OrderingTerm.desc(n.updatedAt),
                (n) => OrderingTerm.asc(n.title),
                (n) => OrderingTerm.asc(n.id),
              ]))
            .get();

    if (allSourceNotes.isEmpty) return BacklinkQueryResult.empty;

    final activeNotes = allSourceNotes.where((n) => !n.isTrashed).toList();
    final trashedCount = allSourceNotes.where((n) => n.isTrashed).length;

    if (activeNotes.isEmpty) {
      return BacklinkQueryResult(
        activeBacklinks: const [],
        trashedBacklinksCount: trashedCount,
      );
    }

    final validSourceIds = activeNotes.map((n) => n.id).toList();
    final tagsMap = await getTagsForNoteIds(validSourceIds);

    final backlinks = <BacklinkItem>[];
    for (final entity in activeNotes) {
      final tags = (tagsMap[entity.id] ?? []).map((t) => t.name).toList();
      final domainNote = Note(
        id: entity.id,
        title: entity.title,
        content: entity.content,
        createdAt: entity.createdAt,
        updatedAt: entity.updatedAt,
        isPinned: entity.isPinned,
        isArchived: entity.isArchived,
        isTrashed: entity.isTrashed,
        deletedAt: entity.deletedAt,
        tags: tags,
      );
      backlinks.add(
        BacklinkItem(
          sourceNote: domainNote,
          occurrencesCount: linkCountsBySource[entity.id] ?? 1,
        ),
      );
    }

    return BacklinkQueryResult(
      activeBacklinks: backlinks,
      trashedBacklinksCount: trashedCount,
    );
  }

  /// Watches reactive backlinks pointing to [targetNoteId].
  Stream<BacklinkQueryResult> watchBacklinksForNote(String targetNoteId) {
    return (select(noteLinksTable)
          ..where((nl) => nl.targetNoteId.equals(targetNoteId)))
        .watch()
        .asyncMap((_) => getBacklinksForNote(targetNoteId));
  }

  /// Fetches outgoing note links originating from [sourceNoteId].
  Future<List<NoteLinkEntity>> getOutgoingLinksForNote(String sourceNoteId) {
    return (select(noteLinksTable)
          ..where((nl) => nl.sourceNoteId.equals(sourceNoteId))
          ..orderBy([(nl) => OrderingTerm.asc(nl.sourceOffset)]))
        .get();
  }

  /// Watches reactive outgoing note links originating from [sourceNoteId].
  Stream<List<NoteLinkEntity>> watchOutgoingLinksForNote(String sourceNoteId) {
    return (select(noteLinksTable)
          ..where((nl) => nl.sourceNoteId.equals(sourceNoteId))
          ..orderBy([(nl) => OrderingTerm.asc(nl.sourceOffset)]))
        .watch();
  }

  // ==========================================
  // QUICK CAPTURE DRAFTS OPERATIONS
  // ==========================================

  /// Saves or updates a quick capture draft.
  Future<void> saveQuickCaptureDraft({
    required String id,
    required String targetNoteId,
    required String content,
    String source = 'widget',
    String? sourceUrl,
    String? titleHint,
    int cursorPosition = 0,
    required DateTime createdAt,
    required DateTime updatedAt,
  }) async {
    await into(quickCaptureDraftsTable).insertOnConflictUpdate(
      QuickCaptureDraftsTableCompanion.insert(
        id: id,
        targetNoteId: targetNoteId,
        content: content,
        source: Value(source),
        sourceUrl: Value(sourceUrl),
        titleHint: Value(titleHint),
        cursorPosition: Value(cursorPosition),
        createdAt: createdAt,
        updatedAt: updatedAt,
      ),
    );
  }

  /// Retrieves a quick capture draft by its session ID.
  Future<QuickCaptureDraftEntity?> getQuickCaptureDraft(String id) {
    return (select(
      quickCaptureDraftsTable,
    )..where((t) => t.id.equals(id))).getSingleOrNull();
  }

  /// Returns all active quick capture drafts ordered newest first.
  Future<List<QuickCaptureDraftEntity>> getAllQuickCaptureDrafts() {
    return (select(
      quickCaptureDraftsTable,
    )..orderBy([(t) => OrderingTerm.desc(t.updatedAt)])).get();
  }

  /// Watches all active quick capture drafts ordered newest first.
  Stream<List<QuickCaptureDraftEntity>> watchQuickCaptureDrafts() {
    return (select(
      quickCaptureDraftsTable,
    )..orderBy([(t) => OrderingTerm.desc(t.updatedAt)])).watch();
  }

  /// Deletes a specific quick capture draft by ID.
  Future<void> deleteQuickCaptureDraft(String id) async {
    await (delete(quickCaptureDraftsTable)..where((t) => t.id.equals(id))).go();
  }

  /// Purges all quick capture drafts.
  Future<void> deleteAllQuickCaptureDrafts() async {
    await delete(quickCaptureDraftsTable).go();
  }

  /// Atomically commits a quick capture note and deletes the associated draft session.
  Future<void> commitQuickCaptureNote({
    required Note note,
    required String draftSessionId,
  }) async {
    await transaction(() async {
      await saveNote(
        id: note.id,
        title: note.title,
        content: note.content,
        createdAt: note.createdAt,
        updatedAt: note.updatedAt,
        isPinned: note.isPinned,
        isArchived: note.isArchived,
        isTrashed: note.isTrashed,
        tags: note.tags,
      );
      await deleteQuickCaptureDraft(draftSessionId);
    });
  }
}
