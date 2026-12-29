fn main() {
    // Exported by the package's preBuild.
    assert_eq!(std::env::var("CRATES_TEST_PRE_BUILD").unwrap(), "yes");
    // Found by walking up from the package.
    let package = std::path::PathBuf::from(std::env::var_os("CARGO_MANIFEST_DIR").unwrap());
    assert!(package.parent().unwrap().join("Cargo.lock").exists());
    // Cargo's target directory is writable above OUT_DIR.
    let out = std::path::PathBuf::from(std::env::var_os("OUT_DIR").unwrap());
    std::fs::create_dir_all(out.join("../../../../doc")).unwrap();
}
