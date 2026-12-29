mod model;
mod picker;
use clap::{Parser, Subcommand};
use model::{DEVICES, Destination, Device};
use std::{
    io::{self, IsTerminal},
    path::PathBuf,
    process::ExitCode,
};

#[derive(Parser)]
#[command(
    version,
    about,
    after_help = "Design preview. All devices are samples. No files are read, written or transmitted."
)]
struct Args {
    #[command(subcommand)]
    command: Option<Command>,
}

#[derive(Subcommand)]
enum Command {
    /// Try the destination picker with sample file names.
    Demo { files: Vec<PathBuf> },
    /// Show the simulated cluster.
    Devices,
    /// Check a send plan against the sample cluster. Requires --dry-run.
    Send {
        #[arg(required = true)]
        files: Vec<PathBuf>,
        #[arg(long)]
        to: String,
        #[arg(long, conflicts_with = "temp")]
        folder: Option<String>,
        #[arg(long,value_parser=["15m","1h","24h"])]
        temp: Option<String>,
        #[arg(long)]
        dry_run: bool,
    },
}

fn summary(files: &[PathBuf]) -> String {
    let name = files
        .first()
        .and_then(|p| p.file_name())
        .map(|n| {
            n.to_string_lossy()
                .chars()
                .map(|ch| if ch.is_control() { '�' } else { ch })
                .collect::<String>()
        })
        .unwrap_or_else(|| "Kyoto guide.pdf".into());
    if files.len() > 1 {
        format!("{name} + {} more", files.len() - 1)
    } else {
        name
    }
}

fn plan(file: &str, device: &Device, destination: Destination) -> String {
    format!(
        "Preview only · {file} → {} · {} · {}",
        device.name,
        destination.label(),
        device.route
    )
}

fn run(args: Args) -> Result<(), String> {
    match args.command.unwrap_or(Command::Demo { files: vec![] }) {
        Command::Devices => {
            println!("Ferry · sample cluster · Home");
            for d in DEVICES {
                println!(
                    "{:8} {:14} {:10} {}",
                    d.id,
                    d.name,
                    d.route,
                    d.default.label()
                );
            }
        }
        Command::Demo { files } => {
            if !io::stdin().is_terminal() || !io::stdout().is_terminal() {
                return Err(
                    "The picker needs a terminal. Try 'ferry devices' or 'ferry send --help'."
                        .into(),
                );
            }
            let file = summary(&files);
            picker::run(&file).map_err(|e| e.to_string())?;
        }
        Command::Send {
            files,
            to,
            folder,
            temp,
            dry_run,
        } => {
            if !dry_run {
                return Err("This build has no transport. Use --dry-run to preview a send.".into());
            }
            let d = DEVICES
                .iter()
                .find(|d| d.id == to)
                .ok_or("Unknown alias. Run 'ferry devices'.")?;
            let destination = d.resolve(folder.as_deref(), temp.as_deref())?;
            println!("{}", plan(&summary(&files), d, destination));
        }
    }
    Ok(())
}
fn main() -> ExitCode {
    match run(Args::parse()) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ferry: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn approved_destinations() {
        let d = &DEVICES[0];
        assert_eq!(
            d.resolve(Some("Travel"), None).unwrap(),
            Destination::Folder("Travel")
        );
        assert!(d.resolve(Some("../outside"), None).is_err());
        assert!(d.resolve(None, Some("12d")).is_err());
        assert!(DEVICES[3].resolve(None, None).is_err());
        for d in DEVICES {
            assert!(d.options().any(|item| item == d.default));
        }
    }
    #[test]
    fn no_ambiguous_or_real_send() {
        assert!(
            Args::try_parse_from([
                "ferry", "send", "a", "--to", "pixel", "--folder", "Inbox", "--temp", "1h"
            ])
            .is_err()
        );
        assert!(
            run(Args::try_parse_from(["ferry", "send", "a", "--to", "pixel"]).unwrap()).is_err()
        );
    }
    #[test]
    fn terminal_escapes_are_neutralized() {
        let file = summary(&[PathBuf::from("/photos/a\x1b[2J.png"), "b.png".into()]);
        assert!(!file.contains('\x1b'));
        assert!(file.ends_with("+ 1 more"));
    }
}
