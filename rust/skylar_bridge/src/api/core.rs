//! Dart-facing API of the bridge crate.
//!
//! This crate is the thin layer between Flutter and the Rust code the
//! desktop app uses: the shared Skylar encryption core and the xmpp-rs chat
//! client. Neither exists yet, so everything here is a stub that proves the
//! binding pipeline (codegen, build, bundling) works on Windows, macOS and
//! Linux. Keep this API small and stable: the blueprint wraps the same core
//! with three binding tools.

/// Version information reported by the native side.
pub struct CoreInfo {
    /// Version of this bridge crate.
    pub bridge_version: String,
    /// Version of the Skylar encryption core, or "stub" until it is linked.
    pub core_version: String,
    /// Target triple the native library was built for.
    pub target: String,
}

#[flutter_rust_bridge::frb(sync)]
pub fn core_info() -> CoreInfo {
    CoreInfo {
        bridge_version: env!("CARGO_PKG_VERSION").to_string(),
        core_version: "stub".to_string(),
        target: format!("{}-{}", std::env::consts::ARCH, std::env::consts::OS),
    }
}

#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reports_versions() {
        let info = core_info();
        assert_eq!(info.bridge_version, env!("CARGO_PKG_VERSION"));
        assert_eq!(info.core_version, "stub");
        assert!(!info.target.is_empty());
    }
}
