//! Links libclonetree for the target, from native/. In a clone of the
//! repository, Zig builds it there first, with `zig build rust-libclonetree` in
//! lib/. The published crate has it already. Where there is none for the
//! target, the crate still builds, and every function returns
//! ErrorKind::OperationUnsupported.

use std::{env, path::PathBuf, process::Command};

fn main() {
    println!("cargo::rustc-check-cfg=cfg(native)");
    let crate_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap());
    let lib_dir = crate_dir.join("../..");
    if lib_dir.join("clonetree/c.zig").exists() {
        for source in ["build.zig", "stack_probe.zig", "clonefile", "clonetree"] {
            println!("cargo::rerun-if-changed={}", lib_dir.join(source).display());
        }
        let status = Command::new("zig")
            .args(["build", "rust-libclonetree"])
            .current_dir(&lib_dir)
            .status()
            .unwrap_or_else(|err| {
                panic!("Building libclonetree in a clone of the repository needs Zig 0.17.1: {err}")
            });
        assert!(status.success(), "zig build rust-libclonetree failed");
    }
    let native = crate_dir.join("native").join(env::var("TARGET").unwrap());
    if native.join("libclonetree.a").exists() {
        println!("cargo::rustc-link-search=native={}", native.display());
        println!("cargo::rustc-link-lib=static=clonetree");
        println!("cargo::rustc-cfg=native");
    }
}
