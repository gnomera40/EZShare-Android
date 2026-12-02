fn main() {
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("android") {
        slint_build::compile("src/main.slint").expect("compile Android UI");
    }
}
