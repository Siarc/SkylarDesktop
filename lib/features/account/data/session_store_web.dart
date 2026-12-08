import 'session_store.dart';

/// Web has no app support directory: keep the session in memory.
SessionStore createFileSessionStore() => MemorySessionStore();
