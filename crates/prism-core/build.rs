fn main() {
    let udl_path = "../../contracts/uniffi/prism_core.udl";
    println!("cargo:rerun-if-changed={udl_path}");
    uniffi::generate_scaffolding_for_crate(udl_path, "prism_core")
        .expect("Failed to generate UniFFI scaffolding from contracts/uniffi/prism_core.udl");
}
