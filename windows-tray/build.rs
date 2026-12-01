fn main() {
    println!("cargo:rerun-if-changed=ezshare.rc");
    println!("cargo:rerun-if-changed=ezshare.ico");
    embed_resource::compile("ezshare.rc", embed_resource::NONE)
        .manifest_required()
        .expect("embed the EZShare icon");
}
