fn main() {
    println!("cargo::rustc-check-cfg=cfg(deterministic_hash)");
}
