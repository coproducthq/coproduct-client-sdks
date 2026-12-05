use std::collections::HashSet;

use coproduct_core::analytics::buffer::EventBuffer;
use coproduct_core::analytics::event::{
    EVENT_SCHEMA_VERSION, EventBatch, MAX_FIELD_CHARS, SdkEvent, bounded, event_type,
};
use tempfile::TempDir;

fn event(kind: &str) -> SdkEvent {
    SdkEvent::new(kind, "anon-1")
}

#[test]
fn a_new_event_has_a_unique_id_and_an_rfc3339_time() {
    let a = event(event_type::PAYWALL_IMPRESSION);
    let b = event(event_type::PAYWALL_IMPRESSION);
    assert_ne!(a.event_id, b.event_id);
    assert_eq!(a.anonymous_id, "anon-1");
    assert!(a.occurred_at.ends_with('Z'), "{}", a.occurred_at);
}

#[test]
fn unset_fields_are_omitted_from_the_wire() {
    let json = serde_json::to_value(event(event_type::IDENTIFY)).unwrap();
    let object = json.as_object().unwrap();
    let keys: HashSet<&str> = object.keys().map(String::as_str).collect();
    assert_eq!(
        keys,
        HashSet::from(["event_id", "event_type", "occurred_at", "anonymous_id"])
    );
}

#[test]
fn the_batch_carries_the_schema_version() {
    let events = vec![event(event_type::IDENTIFY)];
    let json = serde_json::to_value(EventBatch {
        schema_version: EVENT_SCHEMA_VERSION,
        events: &events,
    })
    .unwrap();
    assert_eq!(json["schema_version"], 1);
    assert_eq!(json["events"].as_array().unwrap().len(), 1);
}

#[test]
fn events_survive_a_restart() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("events.ndjson");
    let first = EventBuffer::open(path.clone(), 100);
    first.push(event(event_type::FLOW_STARTED));
    first.push(event(event_type::SCREEN_VIEWED));
    drop(first);
    let second = EventBuffer::open(path, 100);
    assert_eq!(second.len(), 2);
    assert_eq!(second.peek(10)[0].event_type, "flow_started");
}

#[test]
fn a_torn_last_line_loses_only_that_event() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("events.ndjson");
    let buffer = EventBuffer::open(path.clone(), 100);
    buffer.push(event(event_type::FLOW_STARTED));
    drop(buffer);
    let mut text = std::fs::read_to_string(&path).unwrap();
    text.push_str("{\"event_id\":\"cut-off");
    std::fs::write(&path, text).unwrap();
    assert_eq!(EventBuffer::open(path.clone(), 100).len(), 1);
    assert!(!std::fs::read_to_string(&path).unwrap().contains("cut-off"));
}

#[test]
fn the_oldest_events_drop_first_past_the_cap() {
    let buffer = EventBuffer::in_memory(3);
    let ids: Vec<String> = (0..5)
        .map(|_| {
            let e = event(event_type::SCREEN_VIEWED);
            let id = e.event_id.clone();
            buffer.push(e);
            id
        })
        .collect();
    let kept: Vec<String> = buffer.peek(10).into_iter().map(|e| e.event_id).collect();
    assert_eq!(kept, ids[2..].to_vec());
}

#[test]
fn removing_sent_events_rewrites_the_file() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("events.ndjson");
    let buffer = EventBuffer::open(path.clone(), 100);
    let a = event(event_type::FLOW_STARTED);
    let b = event(event_type::SCREEN_VIEWED);
    let (a_id, b_id) = (a.event_id.clone(), b.event_id.clone());
    buffer.push(a);
    buffer.push(b);
    buffer.remove(&HashSet::from([a_id]));
    assert_eq!(buffer.len(), 1);
    let reopened = EventBuffer::open(path, 100);
    assert_eq!(reopened.peek(10)[0].event_id, b_id);
}

#[test]
fn a_field_outside_one_to_the_field_limit_is_not_sent() {
    assert_eq!(bounded("paywall-main").as_deref(), Some("paywall-main"));
    assert_eq!(bounded(""), None);
    assert_eq!(
        bounded(&"x".repeat(MAX_FIELD_CHARS)).map(|s| s.len()),
        Some(MAX_FIELD_CHARS)
    );
    assert_eq!(bounded(&"x".repeat(MAX_FIELD_CHARS + 1)), None);
}

#[test]
fn clear_empties_memory_and_disk() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("events.ndjson");
    let buffer = EventBuffer::open(path.clone(), 100);
    buffer.push(event(event_type::FLOW_STARTED));
    buffer.clear();
    assert_eq!(buffer.len(), 0);
    assert!(!path.exists());
}

#[test]
fn an_event_pushed_after_a_torn_line_is_not_lost() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("events.ndjson");
    let buffer = EventBuffer::open(path.clone(), 100);
    buffer.push(event(event_type::FLOW_STARTED));
    drop(buffer);
    let mut text = std::fs::read_to_string(&path).unwrap();
    text.push_str("{\"event_id\":\"cut-off");
    std::fs::write(&path, text).unwrap();
    let reopened = EventBuffer::open(path.clone(), 100);
    reopened.push(event(event_type::SCREEN_VIEWED));
    drop(reopened);
    assert_eq!(EventBuffer::open(path, 100).len(), 2);
}

#[test]
fn a_line_cut_inside_a_multi_byte_character_keeps_the_other_events() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("events.ndjson");
    let buffer = EventBuffer::open(path.clone(), 100);
    buffer.push(event(event_type::FLOW_STARTED));
    buffer.push(event(event_type::SCREEN_VIEWED));
    drop(buffer);
    let mut bytes = std::fs::read(&path).unwrap();
    bytes.extend_from_slice(b"{\"event_id\":\"caf\xe2");
    std::fs::write(&path, bytes).unwrap();
    assert_eq!(EventBuffer::open(path.clone(), 100).len(), 2);
    let after = std::fs::read(&path).unwrap();
    assert!(!after.contains(&0xe2));
    assert!(after.ends_with(b"\n"));
}

#[test]
fn an_event_pushed_after_a_line_missing_its_newline_is_not_lost() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("events.ndjson");
    let buffer = EventBuffer::open(path.clone(), 100);
    buffer.push(event(event_type::FLOW_STARTED));
    drop(buffer);
    let text = std::fs::read_to_string(&path).unwrap();
    std::fs::write(&path, text.trim_end_matches('\n')).unwrap();
    let reopened = EventBuffer::open(path.clone(), 100);
    reopened.push(event(event_type::SCREEN_VIEWED));
    drop(reopened);
    assert_eq!(EventBuffer::open(path, 100).len(), 2);
}
