fn main() {
    println!("cargo:rerun-if-changed=ezshare.rc");
    println!("cargo:rerun-if-changed=ezshare.manifest");
    if std::env::var("CARGO_CFG_TARGET_ENV").as_deref() == Ok("msvc") {
        println!("cargo:rustc-link-arg=/MANIFEST:NO");
    }
    println!("cargo:rerun-if-changed=ezshare.ico");
    embed_resource::compile("ezshare.rc", embed_resource::NONE)
        .manifest_required()
        .expect("embed the EZShare icon");
}
