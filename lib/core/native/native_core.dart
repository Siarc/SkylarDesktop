import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../src/rust/api/core.dart' as rust;

/// Versions reported by the native Rust library, or `null` when it is not
/// loaded (widget tests run without the native library).
final nativeCoreInfoProvider = Provider<rust.CoreInfo?>((ref) {
  try {
    return rust.coreInfo();
  } catch (_) {
    return null;
  }
});
