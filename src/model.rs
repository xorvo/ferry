#[derive(Debug, Clone, Copy, Eq, PartialEq)]
pub enum Destination {
    Folder(&'static str),
    Temporary(&'static str),
}
use Destination::*;

impl Destination {
    pub fn label(self) -> &'static str {
        match self {
            Folder(name) => name,
            Temporary("15m") => "For 15 minutes",
            Temporary("1h") => "For 1 hour",
            Temporary("24h") => "For 24 hours",
            Temporary(t) => t,
        }
    }
}

pub struct Device {
    pub id: &'static str,
    pub name: &'static str,
    pub route: &'static str,
    pub folders: &'static [&'static str],
    pub default: Destination,
}

impl Device {
    pub fn online(&self) -> bool {
        self.route != "Offline"
    }
    pub fn options(&self) -> impl Iterator<Item = Destination> {
        self.folders
            .iter()
            .copied()
            .map(Folder)
            .chain(["15m", "1h", "24h"].into_iter().map(Temporary))
    }
    pub fn resolve(
        &self,
        folder: Option<&str>,
        temp: Option<&str>,
    ) -> Result<Destination, &'static str> {
        if !self.online() {
            return Err("Device offline. Nothing queued.");
        }
        match (folder, temp) {
            (None, None) => Ok(self.default),
            (Some(_), Some(_)) => Err("Choose either a folder or a lifetime."),
            _ => self
                .options()
                .find(|opt| match opt {
                    Folder(s) => Some(*s) == folder,
                    Temporary(t) => Some(*t) == temp,
                })
                .ok_or("Unsupported destination. Use a listed folder or lifetime."),
        }
    }
}

pub static DEVICES: &[Device] = &[
    Device {
        id: "studio",
        name: "Studio PC",
        route: "LAN",
        folders: &["Downloads", "Travel", "Projects"],
        default: Folder("Downloads"),
    },
    Device {
        id: "pixel",
        name: "Pixel 9",
        route: "Tailscale",
        folders: &["Inbox", "Documents"],
        default: Temporary("1h"),
    },
    Device {
        id: "iphone",
        name: "iPhone",
        route: "LAN",
        folders: &["Inbox", "Travel"],
        default: Folder("Inbox"),
    },
    Device {
        id: "ipad",
        name: "iPad Air",
        route: "Offline",
        folders: &["Inbox"],
        default: Folder("Inbox"),
    },
    Device {
        id: "mini",
        name: "Mac mini",
        route: "Tailscale",
        folders: &["Downloads", "Desktop"],
        default: Folder("Desktop"),
    },
    Device {
        id: "think",
        name: "ThinkPad",
        route: "LAN",
        folders: &["Downloads", "Work"],
        default: Folder("Work"),
    },
    Device {
        id: "deck",
        name: "Studio B",
        route: "LAN",
        folders: &["Inbox", "Builds"],
        default: Folder("Inbox"),
    },
    Device {
        id: "tab",
        name: "Galaxy Tab",
        route: "LAN",
        folders: &["Inbox", "Documents"],
        default: Temporary("1h"),
    },
];
