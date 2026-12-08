import 'archive_cursor_store.dart';

/// No file system (web): the cursor stays in memory.
ArchiveCursorStore? createFileArchiveCursorStore() => null;
