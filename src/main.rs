mod expiry;
mod model;
mod picker;
mod receiver;
mod transport;
mod wire;

use anyhow::{Context, Result, ensure};
use clap::{Args, Parser, Subcommand};
use model::{Config, Destination, INBOX, Lifetime, MAX_FOLDERS};
use std::{
    io::{self, IsTerminal},
    path::PathBuf,
    process::ExitCode,
};
use transport::Source;

#[derive(Parser)]
#[command(
    version,
    about,
    after_help = "First time? Install Ferry on both computers, then run 'ferry pair home user@host'."
)]
struct Cli {
    #[command(subcommand)]
    command: Option<Command>,
}

#[derive(Args)]
struct Choice {
    /// A folder name approved by the receiver.
    #[arg(long, conflicts_with = "temp")]
    folder: Option<String>,
    /// Request a temporary copy on a receiver with expiry enabled.
    #[arg(long)]
    temp: Option<Lifetime>,
}
impl Choice {
    fn resolve(self) -> Option<Destination> {
        self.folder
            .map(Destination::Folder)
            .or_else(|| self.temp.map(Destination::Temporary))
    }
}

#[derive(Subcommand)]
enum Command {
    /// Check a trusted SSH connection and save a destination. Repeat to refresh.
    Pair {
        name: String,
        host: String,
        #[command(flatten)]
        default: Choice,
    },
    /// List saved devices. Add --check to contact them.
    Devices {
        #[arg(long)]
        check: bool,
    },
    /// Remove a sender shortcut. SSH access is managed independently.
    Forget { name: String },
    /// Allow an existing local directory to receive files by name.
    Allow { name: String, directory: PathBuf },
    /// Stop accepting a named destination on this receiver.
    Disallow { name: String },
    /// Show this computer's receive folders and expiry status.
    Status,
    /// Send regular files. Omit --to to open the picker.
    Send {
        #[arg(required = true)]
        files: Vec<PathBuf>,
        #[arg(long)]
        to: Option<String>,
        #[command(flatten)]
        choice: Choice,
        /// Check local input and saved destinations without contacting the receiver.
        #[arg(long)]
        dry_run: bool,
    },
    /// Process expired temporary files once.
    Clean,
    /// Run the local expiry worker in the foreground.
    Maintain,
    #[command(hide = true)]
    Receive,
}

fn run(command: Option<Command>) -> Result<()> {
    match command.unwrap_or(Command::Devices { check: false }) {
        Command::Pair {
            name,
            host,
            default,
        } => {
            let default = default.resolve().unwrap_or_default();
            let device = transport::pair(&name, &host, default)?;
            Config::edit(|cfg| {
                if let Some(existing) = cfg.devices.iter_mut().find(|d| d.name == name) {
                    ensure!(
                        existing.host == host,
                        "{name} is paired to another host. Run 'ferry forget {name}' first."
                    );
                    *existing = device;
                } else {
                    cfg.devices.push(device);
                }
                Ok(())
            })?;
            println!("Paired {name} · {host}");
        }
        Command::Devices { check } => {
            let cfg = Config::read()?;
            if cfg.devices.is_empty() {
                println!("No paired devices. Run 'ferry pair home user@host' to add one.");
            }
            let mut failed = false;
            for d in cfg.devices {
                let status = if check {
                    match transport::pair(&d.name, &d.host, d.default.clone()) {
                        Ok(live) if live.folders == d.folders && live.temporary == d.temporary => {
                            " · ready"
                        }
                        Ok(_) => " · options changed, pair again",
                        Err(e) => {
                            failed = true;
                            eprintln!("{}: {e:#}", d.name);
                            " · unavailable"
                        }
                    }
                } else {
                    ""
                };
                println!(
                    "{} · {} · default {} · {}{}{}",
                    d.name,
                    d.host,
                    d.default.label(),
                    d.folders.join(", "),
                    if d.temporary { " + temporary" } else { "" },
                    status
                );
            }
            ensure!(!failed, "One or more devices are unavailable");
        }
        Command::Forget { name } => {
            Config::edit(|cfg| {
                let i = cfg
                    .devices
                    .iter()
                    .position(|d| d.name == name)
                    .context("Unknown device")?;
                cfg.devices.remove(i);
                Ok(())
            })?;
            println!("Removed {name} from this sender");
        }
        Command::Allow { name, directory } => {
            model::alias(&name)?;
            ensure!(name != INBOX, "Inbox is reserved");
            let dir = directory.canonicalize()?;
            ensure!(
                dir.is_dir() && dir.to_str().is_some(),
                "Expected an existing UTF-8 directory"
            );
            Config::edit(|cfg| {
                ensure!(cfg.folders.len() + 1 < MAX_FOLDERS, "Too many folders");
                ensure!(
                    !cfg.folders.contains_key(&name),
                    "Name already exists. Disallow it first."
                );
                cfg.folders.insert(name.clone(), dir.clone());
                Ok(())
            })?;
            println!("Allowed {name} → {}", dir.display());
        }
        Command::Disallow { name } => {
            Config::edit(|cfg| {
                cfg.folders
                    .remove(&name)
                    .context("Unknown folder or built-in Inbox")?;
                Ok(())
            })?;
            println!("Removed folder {name}. Existing files are unchanged.");
        }
        Command::Status => {
            println!("Inbox → {}", model::home()?.join("Ferry/Inbox").display());
            for (name, path) in Config::read()?.folders {
                println!("{name} → {}", path.display());
            }
            println!(
                "Temporary copies · {}",
                if expiry::active()? {
                    "enabled"
                } else {
                    "disabled"
                }
            );
        }
        Command::Send {
            files,
            to,
            choice,
            dry_run,
        } => {
            let devices = Config::read()?.devices;
            ensure!(
                !devices.is_empty(),
                "No devices. Run 'ferry pair home user@host' first."
            );
            ensure!(files.len() <= 128, "Select up to 128 files per send");
            let sources = files
                .iter()
                .map(|p| Source::open(p).with_context(|| format!("Cannot send {p:?}")))
                .collect::<Result<Vec<_>>>()?;
            let mut names = std::collections::HashSet::new();
            ensure!(
                sources.iter().all(|s| names.insert(&s.name)),
                "Duplicate file names in this batch"
            );
            let choice = choice.resolve();
            let (device, dest) = if let Some(name) = to {
                let device = devices
                    .iter()
                    .find(|d| d.name == name)
                    .context("Unknown device. Run 'ferry devices'.")?;
                (device, choice.unwrap_or_else(|| device.default.clone()))
            } else {
                ensure!(
                    choice.is_none(),
                    "Use --to with --folder or --temp, or select in the picker"
                );
                ensure!(
                    io::stdin().is_terminal() && io::stdout().is_terminal(),
                    "Use --to outside a terminal"
                );
                let label = if sources.len() == 1 {
                    sources[0].name.clone()
                } else {
                    format!("{} + {} more", sources[0].name, sources.len() - 1)
                };
                let Some((i, dest)) = picker::run(&devices, &label, dry_run)? else {
                    return Ok(());
                };
                (&devices[i], dest)
            };
            ensure!(
                device.options().contains(&dest),
                "Destination unavailable. Run 'ferry devices' or pair again to refresh."
            );
            for (index, source) in sources.into_iter().enumerate() {
                if dry_run {
                    println!(
                        "Dry run · {} → {} · {}",
                        source.name,
                        device.name,
                        dest.label()
                    );
                } else {
                    eprintln!(
                        "Sending {} → {} · {}",
                        source.name,
                        device.name,
                        dest.label()
                    );
                    source.send(device, dest.clone()).with_context(|| {
                        format!(
                            "Stopped at file {} of {}. Nothing queued",
                            index + 1,
                            files.len()
                        )
                    })?;
                }
            }
        }
        Command::Receive => receiver::run()?,
        Command::Clean => expiry::sweep(expiry::now()?)?,
        Command::Maintain => expiry::run()?,
    }
    Ok(())
}

fn main() -> ExitCode {
    match run(Cli::parse().command) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ferry: {e:#}");
            ExitCode::FAILURE
        }
    }
}
