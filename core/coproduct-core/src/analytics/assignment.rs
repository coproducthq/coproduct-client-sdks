use std::collections::{BTreeSet, HashMap, HashSet};
use std::path::PathBuf;

use parking_lot::Mutex;
use serde::{Deserialize, Serialize};

/// Most placement flags one install remembers. Past the cap, a host read that
/// names the flag again still logs, and so does a plain read that serves a
/// variation, but a plain read that serves the caller's default logs nothing
pub const MAX_PLACEMENT_FLAGS: usize = 64;
/// Most sent assignments remembered for one snapshot version. Past it the set
/// starts over, so at worst an assignment is sent twice and the server keeps both
pub const MAX_LOGGED_ASSIGNMENTS: usize = 512;
/// Most flow-to-variation links held in memory
pub const MAX_LINKED_FLOWS: usize = 64;

#[derive(Debug, Default, Serialize, Deserialize)]
#[serde(default)]
struct AssignmentState {
    snapshot_version: Option<u64>,
    logged: HashSet<String>,
    placement_flags: BTreeSet<String>,
}

/// Which flags the host reads as placements, and which assignments were already
/// sent for the held snapshot version. With a path, every change rewrites one
/// small JSON file, so a restart keeps both. File errors are logged and never
/// reach the caller, because losing analytics must not affect the app
#[derive(Debug)]
pub struct AssignmentLog {
    path: Option<PathBuf>,
    state: Mutex<AssignmentState>,
    flows: Mutex<HashMap<String, String>>,
}

impl AssignmentLog {
    pub fn in_memory() -> Self {
        Self {
            path: None,
            state: Mutex::new(AssignmentState::default()),
            flows: Mutex::new(HashMap::new()),
        }
    }

    /// Load the file at `path`. A missing or unreadable file starts empty
    pub fn open(path: PathBuf) -> Self {
        let state = match std::fs::read(&path) {
            Ok(bytes) => serde_json::from_slice(&bytes).unwrap_or_else(|error| {
                tracing::warn!(%error, "assignment log unreadable, starting empty");
                AssignmentState::default()
            }),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                AssignmentState::default()
            }
            Err(error) => {
                tracing::warn!(%error, "assignment log read failed, starting empty");
                AssignmentState::default()
            }
        };
        Self {
            path: Some(path),
            state: Mutex::new(state),
            flows: Mutex::new(HashMap::new()),
        }
    }

    /// Remember that the host reads `flag_key` as a placement
    pub fn note_placement(&self, flag_key: &str) {
        let mut state = self.state.lock();
        if state.placement_flags.contains(flag_key)
            || state.placement_flags.len() >= MAX_PLACEMENT_FLAGS
        {
            return;
        }
        state.placement_flags.insert(flag_key.to_string());
        self.persist(&state);
    }

    pub fn is_placement(&self, flag_key: &str) -> bool {
        self.state.lock().placement_flags.contains(flag_key)
    }

    /// Record an assignment and report whether it is new for `snapshot_version`.
    /// A different version forgets the assignments of the previous one
    pub fn first_assignment(
        &self,
        snapshot_version: u64,
        anonymous_id: &str,
        flag_key: &str,
        variation_key: &str,
    ) -> bool {
        let mut state = self.state.lock();
        if state.snapshot_version != Some(snapshot_version) {
            state.snapshot_version = Some(snapshot_version);
            state.logged.clear();
        }
        if state.logged.len() >= MAX_LOGGED_ASSIGNMENTS {
            state.logged.clear();
        }
        // The unit separator keeps ("ab", "c") apart from ("a", "bc")
        if !state.logged.insert(format!(
            "{anonymous_id}\u{1f}{flag_key}\u{1f}{variation_key}"
        )) {
            return false;
        }
        self.persist(&state);
        true
    }

    /// Forget which assignments were sent, so the next read of each placement logs again
    pub fn forget_logged(&self) {
        let mut state = self.state.lock();
        if state.logged.is_empty() {
            return;
        }
        state.logged.clear();
        self.persist(&state);
    }

    /// Remember the variation that served `flow_id` through a placement flag
    pub fn link_flow(&self, flow_id: &str, variation_key: &str) {
        let mut flows = self.flows.lock();
        if flows.len() >= MAX_LINKED_FLOWS && !flows.contains_key(flow_id) {
            flows.clear();
        }
        flows.insert(flow_id.to_string(), variation_key.to_string());
    }

    /// The variation that served `flow_id`, if a placement read linked it
    pub fn flow_variation(&self, flow_id: &str) -> Option<String> {
        self.flows.lock().get(flow_id).cloned()
    }

    fn persist(&self, state: &AssignmentState) {
        let Some(path) = &self.path else { return };
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let Ok(bytes) = serde_json::to_vec(state) else {
            return;
        };
        let staging = crate::cache::staging_path(path);
        let result = std::fs::write(&staging, bytes).and_then(|()| std::fs::rename(&staging, path));
        if let Err(error) = result {
            tracing::warn!(%error, "assignment log write failed");
        }
    }
}
