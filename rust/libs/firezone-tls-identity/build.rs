fn main() {
    println!("cargo::rustc-check-cfg=cfg(system_certs)");
}
