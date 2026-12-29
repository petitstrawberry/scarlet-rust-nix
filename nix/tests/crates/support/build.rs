fn main() {
    // What Cargo promises build scripts, and what they hand back.
    assert_eq!(std::env::var("CARGO_CFG_TARGET_OS").unwrap(), "scarlet");
    assert!(std::env::var_os("CARGO_FEATURE_EXTRA").is_some());
    let out = std::path::PathBuf::from(std::env::var_os("OUT_DIR").unwrap());
    std::fs::write(out.join("generated.rs"), "pub fn generated() -> u32 { 1 }\n").unwrap();
    println!("cargo::rustc-check-cfg=cfg(from_script)");
    println!("cargo::rustc-cfg=from_script");
    println!("cargo::rustc-env=FROM_SCRIPT=yes");
}
