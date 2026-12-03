//! Links libclonefile for the target, from native/. In a clone of the
//! repository, Zig builds it there first, with `zig build rust-clonefile` in
//! lib/. The published crate has it already. Where there is none for the
//! target, the crate still builds, and clone returns
//! Error::OperationUnsupported.

use std::{env, path::PathBuf, process::Command};

fn main() {
    println!("cargo::rustc-check-cfg=cfg(native)");
    let crate_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let lib_dir = crate_dir.join("../..");
    if lib_dir.join("clonefile/c.zig").exists() {
        for source in ["build.zig", "stack_probe.zig", "clonefile"] {
            println!("cargo::rerun-if-changed={}", lib_dir.join(source).display());
        }
        let status = Command::new("zig")
            .args(["build", "rust-clonefile"])
            .current_dir(&lib_dir)
            .status()
            .unwrap_or_else(|err| {
                panic!("Building clonefile in a clone of the repository needs Zig 0.17.1: {err}")
            });
        assert!(status.success(), "zig build rust-clonefile failed");
    }
    let native = crate_dir.join("native").join(env::var("TARGET").unwrap());
    if native.join("libclonefile.a").exists() {
        println!("cargo::rustc-link-search=native={}", native.display());
        println!("cargo::rustc-link-lib=static=clonefile");
        println!("cargo::rustc-cfg=native");
    }
}
