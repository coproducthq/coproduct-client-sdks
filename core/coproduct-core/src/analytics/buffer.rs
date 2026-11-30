use std::collections::{HashSet, VecDeque};
use std::io::Write;
use std::path::PathBuf;

use parking_lot::Mutex;

use super::event::SdkEvent;

/// Most events the buffer holds. A new event past the cap drops the oldest
pub const MAX_BUFFERED_EVENTS: usize = 1_000;

/// Events waiting to be sent. With a path, each push appends one NDJSON line, so
/// a restart or a kill keeps what was recorded. File errors are logged and never
/// reach the caller, because losing analytics must not affect the app
#[derive(Debug)]
pub struct EventBuffer {
    path: Option<PathBuf>,
    max: usize,
    events: Mutex<VecDeque<SdkEvent>>,
}

impl EventBuffer {
    pub fn in_memory(max: usize) -> Self {
        Self {
            path: None,
            max,
            events: Mutex::new(VecDeque::new()),
        }
    }

    /// Load the file at `path`, skipping any line that does not parse, and keep
    /// only the newest `max` events
    pub fn open(path: PathBuf, max: usize) -> Self {
        let mut skipped = false;
        let mut events: VecDeque<SdkEvent> = match std::fs::read_to_string(&path) {
            Ok(text) => text
                .lines()
                .filter(|line| !line.trim().is_empty())
                .filter_map(|line| {
                    let parsed = serde_json::from_str::<SdkEvent>(line).ok();
                    skipped |= parsed.is_none();
                    parsed
                })
                .collect(),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => VecDeque::new(),
            Err(error) => {
                tracing::warn!(%error, "event buffer read failed, starting empty");
                VecDeque::new()
            }
        };
        let mut trimmed = false;
        while events.len() > max {
            events.pop_front();
            trimmed = true;
        }
        let buffer = Self {
            path: Some(path),
            max,
            events: Mutex::new(events),
        };
        if skipped || trimmed {
            // A torn line has no trailing newline, so the next append would
            // fuse with it and lose a good event. Rewriting drops it
            buffer.rewrite(&buffer.events.lock());
        }
        buffer
    }

    pub fn len(&self) -> usize {
        self.events.lock().len()
    }

    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    pub fn push(&self, event: SdkEvent) {
        let mut events = self.events.lock();
        events.push_back(event);
        if events.len() > self.max {
            events.pop_front();
            self.rewrite(&events);
        } else if let Some(last) = events.back() {
            self.append(last);
        }
    }

    /// The oldest `n` events, left in the buffer
    pub fn peek(&self, n: usize) -> Vec<SdkEvent> {
        self.events.lock().iter().take(n).cloned().collect()
    }

    /// Drop the events with these ids, after they were sent
    pub fn remove(&self, ids: &HashSet<String>) {
        let mut events = self.events.lock();
        let before = events.len();
        events.retain(|event| !ids.contains(&event.event_id));
        if events.len() != before {
            self.rewrite(&events);
        }
    }

    pub fn clear(&self) {
        self.events.lock().clear();
        if let Some(path) = &self.path
            && let Err(error) = std::fs::remove_file(path)
            && error.kind() != std::io::ErrorKind::NotFound
        {
            tracing::warn!(%error, "event buffer delete failed");
        }
    }

    fn append(&self, event: &SdkEvent) {
        let Some(path) = &self.path else { return };
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let Ok(mut line) = serde_json::to_string(event) else {
            return;
        };
        line.push('\n');
        let result = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(path)
            .and_then(|mut file| file.write_all(line.as_bytes()));
        if let Err(error) = result {
            tracing::warn!(%error, "event buffer append failed");
        }
    }

    fn rewrite(&self, events: &VecDeque<SdkEvent>) {
        let Some(path) = &self.path else { return };
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let mut text = String::new();
        for event in events {
            if let Ok(line) = serde_json::to_string(event) {
                text.push_str(&line);
                text.push('\n');
            }
        }
        let staging = crate::cache::staging_path(path);
        let result = std::fs::write(&staging, text).and_then(|()| std::fs::rename(&staging, path));
        if let Err(error) = result {
            tracing::warn!(%error, "event buffer rewrite failed");
        }
    }
}
