use crate::model::{Destination, Device};
use crossterm::event::{self, Event, KeyCode, KeyEventKind, KeyModifiers};
use ratatui::{
    prelude::*,
    widgets::{Block, Paragraph},
};
use std::io;

// Cheers 1.2 dark palette. Highlight the whole line without moving its contents.
const CANVAS: Color = Color::Rgb(8, 9, 8);
const LIME: Color = Color::Rgb(193, 252, 76);
const INK: Color = Color::Rgb(252, 252, 249);
const SUB: Color = Color::Rgb(165, 167, 163);
const PRESS: Color = Color::Rgb(38, 49, 27);

struct Picker<'a> {
    devices: &'a [Device],
    peer: usize,
    choice: Option<usize>,
    dry_run: bool,
}

enum Action {
    Continue,
    Cancel,
    Select(usize, Destination),
}

impl Picker<'_> {
    fn count(&self) -> usize {
        if self.choice.is_some() {
            self.devices[self.peer].options().len()
        } else {
            self.devices.len()
        }
    }

    fn selected(&self) -> usize {
        self.choice.unwrap_or(self.peer)
    }

    fn move_to(&mut self, pos: usize) {
        if let Some(choice) = &mut self.choice {
            *choice = pos
        } else {
            self.peer = pos
        }
    }

    fn select(&self) -> Action {
        let device = &self.devices[self.peer];
        let dest = self
            .choice
            .map(|i| device.options()[i].clone())
            .unwrap_or_else(|| device.default.clone());
        Action::Select(self.peer, dest)
    }

    fn key(&mut self, key: KeyCode) -> Action {
        use KeyCode::*;
        match key {
            Char('q') => return Action::Cancel,
            Esc if self.choice.is_none() => return Action::Cancel,
            Esc | Left | Char('h') => self.choice = None,
            Right | Char('l') if self.choice.is_none() => {
                let d = &self.devices[self.peer];
                self.choice = d.options().iter().position(|v| v == &d.default);
            }
            Up | Char('k') => self.move_to((self.selected() + self.count() - 1) % self.count()),
            Down | Char('j') => self.move_to((self.selected() + 1) % self.count()),
            Char(n @ '1'..='9') => {
                let i = n as usize - '1' as usize;
                if i < self.count() {
                    self.move_to(i);
                    return self.select();
                }
            }
            Enter => return self.select(),
            _ => {}
        }
        Action::Continue
    }

    fn draw(&self, frame: &mut Frame, file: &str) {
        let area = frame.area();
        frame.render_widget(Block::new().bg(CANVAS), area);
        if area.width < 32 || area.height < 10 {
            frame.render_widget(
                Paragraph::new("Ferry · resize to 32×10 or more. q quits").fg(SUB),
                area,
            );
            return;
        }
        let width = (area.width - 2).min(76);
        let height = area.height.min(26);
        let x = (area.width - width) / 2;
        let y = (area.height - height) / 2;
        let region = |row| Rect::new(x, y + row, width, 1);
        let menu = self.choice.is_some();
        let peer = &self.devices[self.peer];
        let heading = if menu { peer.name.as_str() } else { "Send to" };
        let verb = if self.dry_run { "Dry run" } else { "Send" };
        frame.render_widget(
            Line::from(vec![
                "F E R R Y".fg(SUB).bold(),
                if self.dry_run {
                    "    DRY RUN".fg(LIME)
                } else {
                    "".fg(LIME)
                },
            ]),
            region(0),
        );
        frame.render_widget(
            Line::from(vec![
                heading.fg(INK).bold(),
                format!("  {}", self.count()).fg(LIME),
            ]),
            region(2),
        );
        frame.render_widget(Line::from(file.to_owned().fg(SUB)), region(3));
        let available = usize::from(height - 8);
        let step = if available >= self.count() * 2 { 2 } else { 1 };
        let slots = (available / step).min(self.count());
        let offset = self.selected().saturating_sub(slots - 1);
        let options = peer.options();
        for (line, i) in (offset..offset + slots).enumerate() {
            let selected = i == self.selected();
            let (name, detail, extra) = if menu {
                let dest = &options[i];
                (
                    dest.label(),
                    if matches!(dest, Destination::Folder(_)) {
                        "Keep"
                    } else {
                        "Temporary"
                    },
                    if *dest == peer.default { "Default" } else { "" },
                )
            } else {
                let device = &self.devices[i];
                (
                    device.name.as_str(),
                    device.default.label(),
                    device.host.as_str(),
                )
            };
            let color = if selected { LIME } else { INK };
            let num = if i < 9 {
                (i + 1).to_string()
            } else {
                " ".into()
            };
            let mut spans = vec![
                if selected {
                    "▏".fg(LIME)
                } else {
                    " ".fg(SUB)
                },
                format!(" {num}  ").fg(if selected { LIME } else { SUB }),
            ];
            if width >= 54 {
                spans.push(format!("{name:<21.20}").fg(color));
                spans.push(format!("{detail:<18.17}").fg(SUB));
                spans.push(extra.fg(SUB));
            } else {
                spans.push(format!("{name:<17.16}").fg(color));
                spans.push(detail.fg(SUB));
            }
            let row = region(5 + (line * step) as u16);
            if selected {
                frame.render_widget(Block::new().bg(PRESS), row)
            }
            frame.render_widget(Line::from(spans), row);
        }
        let status = if menu {
            format!("{} · this send only", options[self.selected()].label())
        } else {
            format!("{} · {}", peer.name, peer.default.label())
        };
        frame.render_widget(Line::from(status.fg(SUB)), region(height - 3));
        let back = if menu { "← Back" } else { "→ Options" };
        let keys = if width >= 57 {
            format!("↑↓ Move    {back}    Enter {verb}    q Quit")
        } else {
            format!("{back}  Enter {verb}")
        };
        frame.render_widget(Line::from(keys.fg(SUB)), region(height - 1));
    }
}

pub fn run(
    devices: &[Device],
    file: &str,
    dry_run: bool,
) -> io::Result<Option<(usize, Destination)>> {
    let mut picker = Picker {
        devices,
        peer: 0,
        choice: None,
        dry_run,
    };
    let mut terminal = ratatui::try_init()?;
    let result = (|| loop {
        let area = terminal.draw(|f| picker.draw(f, file))?.area;
        if let Event::Key(k) = event::read()? {
            if k.kind != KeyEventKind::Press {
                continue;
            }
            if k.modifiers.contains(KeyModifiers::CONTROL) && k.code == KeyCode::Char('c') {
                break Ok(None);
            }
            if k.modifiers
                .intersects(KeyModifiers::CONTROL | KeyModifiers::ALT)
            {
                continue;
            }
            if (area.width < 32 || area.height < 10)
                && !matches!(k.code, KeyCode::Char('q') | KeyCode::Esc)
            {
                continue;
            }
            match picker.key(k.code) {
                Action::Cancel => break Ok(None),
                Action::Select(i, dest) => break Ok(Some((i, dest))),
                Action::Continue => {}
            }
        }
    })();
    ratatui::restore();
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::model::Lifetime;
    use KeyCode::*;
    #[test]
    fn real_devices_and_one_time_override() {
        let devices = vec![Device {
            name: "studio".into(),
            host: "user@studio".into(),
            folders: vec!["Inbox".into(), "Travel".into()],
            temporary: true,
            default: Destination::default(),
        }];
        let mut picker = Picker {
            devices: &devices,
            peer: 0,
            choice: None,
            dry_run: false,
        };
        assert!(matches!(picker.key(Char('9')), Action::Continue));
        picker.key(Right);
        assert!(matches!(
            picker.key(Char('4')),
            Action::Select(0, Destination::Temporary(Lifetime::Hour))
        ));
        picker.key(Esc);
        assert!(
            matches!(picker.key(Enter), Action::Select(0,Destination::Folder(ref label)) if label=="Inbox")
        );
        for (w, h) in [(80, 24), (50, 14), (32, 10), (20, 5)] {
            let mut t = Terminal::new(ratatui::backend::TestBackend::new(w, h)).unwrap();
            t.draw(|f| picker.draw(f, "京都.pdf")).unwrap();
        }
        assert!(matches!(picker.key(Esc), Action::Cancel));
    }
}
