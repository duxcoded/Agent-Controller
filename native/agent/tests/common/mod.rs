//! Shared test helpers.
#![allow(dead_code)]
use std::path::PathBuf;

/// The `fake_claude` example, built by `cargo test`. It sits next to the test binary's
/// `deps` folder; depending on the platform Cargo names it `fake_claude[.exe]` or
/// `fake_claude-<hash>[.exe]`. Works with any CARGO_TARGET_DIR.
pub fn fake_claude()->PathBuf{example("fake_claude")}

/// An example binary built by `cargo test` (see `fake_claude`).
pub fn example(name:&str)->PathBuf{
    let ext=if cfg!(windows){".exe"}else{""};
    // The test binary sits in <profile>/deps (older Cargo) or deeper under <profile>/build (newer
    // Cargo); the examples are in <profile>/examples, so walk up until that folder exists.
    let examples=std::env::current_exe().ok().and_then(|p|p.ancestors().skip(1).map(|d|d.join("examples")).find(|e|e.is_dir()))
        .unwrap_or_else(||PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("..").join("target").join("debug").join("examples"));
    let plain=examples.join(format!("{name}{ext}"));
    if plain.is_file(){return plain;}
    std::fs::read_dir(&examples).ok().into_iter().flatten().flatten().map(|e|e.path())
        .find(|p|p.file_name().and_then(|n|n.to_str()).is_some_and(|n|n.starts_with(&format!("{name}-"))&&n.ends_with(ext)&&(ext.is_empty()&&!n.contains('.')||!ext.is_empty())))
        .unwrap_or(plain)
}
