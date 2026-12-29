/// Exported from the cdylib; also used by the binaries through the rlib.
#[unsafe(no_mangle)]
pub extern "C" fn crates_app_answer() -> u32 {
    crates_macros::answer!() + crates_support::generated()
}
