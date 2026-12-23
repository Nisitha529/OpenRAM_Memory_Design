// Link with link.ld (RAM at 0x8000_0000).
fn main() {
    let dir = std::env::var("CARGO_MANIFEST_DIR").unwrap();
    println!("cargo:rustc-link-arg=-T{}/link.ld", dir);
    println!("cargo:rerun-if-changed=link.ld");
}
