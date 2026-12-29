fn main() {
    // Exported by the package's preBuild.
    assert_eq!(std::env::var("CRATES_TEST_PRE_BUILD").unwrap(), "yes");
}
