// Read from outside the package, which the builder has to notice.
const SHARED: &str = include_str!("../../shared/marker.txt");

fn main() {
    println!("{} {} {}", env!("CARGO_PKG_VERSION"), SHARED, crates_app::crates_app_answer());
}
