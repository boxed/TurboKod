//! `tk-claude`: keeps one Claude Code process running per conversation and
//! relays it to any number of viewers (docs/claude-relay.md).
//!
//! `tk-claude attach <dir> …` is what a viewer runs. It bridges its stdin and
//! stdout to the session's daemon, starting that first when it isn't
//! running. `tk-claude join <dir>` does the same for a session that's already
//! being served, and never starts anything. `tk-claude stop <dir>` ends the
//! session. The daemon (`serve`, internal) owns the Claude process, logs
//! what it says, and answers on a unix socket in the session's directory.

mod attach;
mod events;
mod history;
mod resume;
mod serve;

use std::path::PathBuf;

const USAGE: &str = "usage: tk-claude attach <dir> [--project P] [--cwd C] [--resume SESSION] \
[--prompt TEXT] [--from N]
       tk-claude join <dir> [--from N]
       tk-claude stop <dir>";

fn main() {
    // Rust ignores SIGPIPE, so a closed pipe is a write error here.
    let args: Vec<String> = std::env::args().skip(1).collect();
    let (Some(command), Some(dir)) = (args.first(), args.get(1)) else {
        eprintln!("{USAGE}");
        std::process::exit(2);
    };
    let dir = PathBuf::from(dir);
    let result = match command.as_str() {
        "attach" => attach::Options::parse(&args[2..]).and_then(|options| attach::run(&dir, options)),
        "join" => attach::Options::parse(&args[2..]).and_then(|options| attach::join(&dir, options)),
        "stop" => attach::stop(&dir),
        "serve" => serve::run(&dir),
        _ => Err(USAGE.to_string()),
    };
    if let Err(message) = result {
        // On stdout as an event too: that's the stream a viewer reads.
        println!("-\t{}", events::relay("failed", &[("message", message.as_str().into())]));
        eprintln!("tk-claude: {message}");
        std::process::exit(1);
    }
}
