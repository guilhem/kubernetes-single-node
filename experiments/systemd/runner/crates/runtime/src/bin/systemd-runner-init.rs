fn main() {
    match systemd_runner::launch() {
        Ok(status) => std::process::exit(status),
        Err(error) => {
            eprintln!("{error:#}");
            std::process::exit(125);
        }
    }
}
