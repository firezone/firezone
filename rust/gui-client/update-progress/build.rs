fn main() {
    #[cfg(target_os = "windows")]
    embed_resource::compile("update-progress.rc", embed_resource::NONE)
        .manifest_required()
        .expect("Failed to embed the manifest");
}
