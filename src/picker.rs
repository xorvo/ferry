use crate::model::{DEVICES, Destination};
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

#[derive(Default)]
struct Picker {
    peer: usize,
    choice: Option<usize>,
    notice: Option<String>,
}

impl Picker {
    fn count(&self) -> usize {
        if self.choice.is_some() {
            DEVICES[self.peer].options().count()
        } else {
            DEVICES.len()
        }
    }
    fn selected(&self) -> usize {
        self.choice.unwrap_or(self.peer)
    }
    fn move_to(&mut self, pos: usize) {
        self.notice = None;
        if let Some(idx) = &mut self.choice {
            *idx = pos
        } else {
            self.peer = pos
        }
    }
    fn preview(&mut self) {
        let d = &DEVICES[self.peer];
        if !d.online() {
            self.notice = Some("Offline · nothing queued".into());
            return;
        }
        let value = self
            .choice
            .take()
            .and_then(|idx| d.options().nth(idx))
            .unwrap_or(d.default);
        self.notice = Some(format!("Preview · {} → {}", d.name, value.label()));
    }
    fn key(&mut self, key: KeyCode) -> bool {
        use KeyCode::*;
        match key {
            Char('q') => return false,
            Esc if self.choice.is_none() => return false,
            Esc | Left | Char('h') => {
                self.choice = None;
                self.notice = None;
            }
            Right | Char('l') if self.choice.is_none() => {
                let d = &DEVICES[self.peer];
                if d.online() {
                    self.choice = d.options().position(|v| v == d.default);
                    self.notice = None;
                } else {
                    self.notice = Some("Offline · nothing queued".into())
                }
            }
            Up | Char('k') => self.move_to((self.selected() + self.count() - 1) % self.count()),
            Down | Char('j') => self.move_to((self.selected() + 1) % self.count()),
            Char(n @ '1'..='8') => {
                let idx = n as usize - '1' as usize;
                if idx < self.count() {
                    self.move_to(idx);
                    self.preview()
                }
            }
            Enter => self.preview(),
            _ => {}
        }
        true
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
        let width = (area.width - 2).min(70);
        let height = area.height.min(if area.height >= 24 { 24 } else { 17 });
        let x = (area.width - width) / 2;
        let y = (area.height - height) / 2;
        let region = |row: u16| Rect::new(x, y + row, width, 1);
        let wide = width >= 49;
        let peer = &DEVICES[self.peer];
        let menu = self.choice.is_some();
        let heading = if menu { peer.name } else { "Send to" };
        frame.render_widget(
            Line::from(vec!["F E R R Y".fg(SUB).bold(), "    PREVIEW".fg(LIME)]),
            region(0),
        );
        frame.render_widget(
            Line::from(vec![
                heading.fg(INK).bold(),
                format!("  {}", self.count()).fg(LIME),
            ]),
            region(2),
        );
        frame.render_widget(Line::from(file.to_string().fg(SUB)), region(3));
        let available = usize::from(height - 8);
        let step = if available >= self.count() * 2 { 2 } else { 1 };
        let slots = (available / step).min(self.count());
        let offset = self.selected().saturating_sub(slots - 1);
        for (line, i) in (offset..offset + slots).enumerate() {
            let selected = i == self.selected();
            let (name, target, route, online) = if menu {
                let dest = peer.options().nth(i).unwrap();
                let kind = match dest {
                    Destination::Folder(_) => "Keep",
                    Destination::Temporary(_) => "Temporary",
                };
                (
                    dest.label(),
                    kind,
                    if dest == peer.default { "Default" } else { "" },
                    true,
                )
            } else {
                let d = &DEVICES[i];
                (d.name, d.default.label(), d.route, d.online())
            };
            let mut spans = vec![
                if selected {
                    "▏".fg(LIME)
                } else {
                    " ".fg(SUB)
                },
                format!(" {number}  ", number = i + 1).fg(if selected { LIME } else { SUB }),
                format!("{name:<15}").fg(if !online {
                    SUB
                } else if selected {
                    LIME
                } else {
                    INK
                }),
            ];
            if wide {
                spans.push(format!("{target:<17}").fg(SUB));
                spans.push(route.fg(if online { SUB } else { Color::Yellow }));
            } else if !online || menu {
                spans.push(route.fg(SUB))
            } else {
                spans.push(target.fg(SUB))
            }
            let r = region(5 + (line * step) as u16);
            if selected {
                frame.render_widget(Block::new().bg(PRESS), r)
            }
            frame.render_widget(Line::from(spans), r);
        }
        let status = self.notice.clone().unwrap_or_else(|| {
            if menu {
                format!("{} · choose once", peer.name)
            } else if !peer.online() {
                "Offline · nothing queued".into()
            } else {
                format!("{} · {}", peer.default.label(), peer.route)
            }
        });
        frame.render_widget(
            Line::from(status.fg(if self.notice.is_some() { LIME } else { SUB })),
            region(height - 3),
        );
        let keys = match (menu, width >= 62) {
            (true, true) => "↑↓  Navigate    Enter  Preview    ←  Back    q  Quit",
            (false, true) => "1–8  Pick    ↑↓  Move    →  Options    Enter  Pick    q  Quit",
            (true, false) => "↑↓ Move   ← Back   q Quit",
            (false, false) => "1–8 Pick   → Options   q Quit",
        };
        frame.render_widget(Line::from(keys.fg(SUB)), region(height - 1));
    }
}

pub fn run(file: &str) -> io::Result<()> {
    let mut picker = Picker::default();
    let mut terminal = ratatui::try_init()?;
    let result = (|| {
        loop {
            terminal.draw(|f| picker.draw(f, file))?;
            if let Event::Key(k) = event::read()? {
                if k.kind != KeyEventKind::Press {
                    continue;
                }
                if k.modifiers.contains(KeyModifiers::CONTROL) && k.code == KeyCode::Char('c') {
                    break;
                }
                if !picker.key(k.code) {
                    break;
                }
            }
        }
        Ok(())
    })();
    ratatui::restore();
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use KeyCode::*;
    #[test]
    fn alternate_does_not_change_default() {
        let mut p = Picker::default();
        p.key(Right);
        p.key(Char('5'));
        assert!(p.notice.as_ref().unwrap().contains("1 hour"));
        p.key(Enter);
        assert!(p.notice.unwrap().ends_with("Downloads"));
    }
    #[test]
    fn unavailable_and_back() {
        let mut p = Picker::default();
        p.key(Char('4'));
        p.key(Right);
        assert!(p.choice.is_none());
        assert!(p.notice.as_ref().unwrap().contains("Offline"));
        p.key(Up);
        p.key(Right);
        assert!(p.key(Esc));
        assert!(!p.key(Esc));
    }
    #[test]
    fn render_all_rows() {
        for (w, h) in [(80, 24), (50, 14), (32, 10), (20, 5)] {
            let mut terminal = Terminal::new(ratatui::backend::TestBackend::new(w, h)).unwrap();
            let mut p = Picker::default();
            for _ in 0..DEVICES.len() {
                terminal.draw(|frame| p.draw(frame, "京都.pdf")).unwrap();
                if w >= 32 {
                    let cells = terminal
                        .backend()
                        .buffer()
                        .content()
                        .iter()
                        .map(|c| c.symbol())
                        .collect::<String>();
                    assert!(cells.contains(DEVICES[p.peer].name));
                }
                p.key(Down);
            }
        }
    }
}
