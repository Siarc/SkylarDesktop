import 'outbox_store.dart';

/// No file system (web): the outbox stays in memory.
OutboxStore? createFileOutboxStore() => null;
