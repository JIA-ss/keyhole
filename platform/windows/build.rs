fn main() {
    embed_resource::compile("client.rc", embed_resource::NONE)
        .manifest_required()
        .expect("Windows resource compiler is required");
}
