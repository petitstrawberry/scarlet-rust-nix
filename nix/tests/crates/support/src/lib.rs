#[cfg(not(from_script))]
compile_error!("the build script's cfg is missing");
#[cfg(not(feature = "extra"))]
compile_error!("the feature is missing");

pub const FROM_SCRIPT: &str = env!("FROM_SCRIPT");
include!(concat!(env!("OUT_DIR"), "/generated.rs"));
