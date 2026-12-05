use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;
use uuid::Uuid;

/// Version of the event batch the sender produces
pub const EVENT_SCHEMA_VERSION: u32 = 1;

/// Largest serialized size of one event. The server rejects a larger event
pub const MAX_EVENT_BYTES: usize = 2048;

/// Longest string field the server accepts, in UTF-16 code units
pub const MAX_FIELD_CHARS: usize = 128;

/// Longest purchase identifier (`product_id`, `transaction_id`) the server
/// accepts, in UTF-16 code units
pub const MAX_PURCHASE_ID_CHARS: usize = 256;

/// The `purchase_result` values the server accepts
pub const PURCHASE_RESULTS: &[&str] = &["success", "cancel", "fail"];

/// The `action_id` values the server accepts on `paywall_action_tapped`
pub const PAYWALL_ACTIONS: &[&str] = &["purchase", "restore", "dismiss"];

/// The value when it fits the server's string rule (1 to `MAX_FIELD_CHARS`),
/// otherwise `None`, so an out-of-range value is omitted instead of getting
/// the whole event rejected
pub fn bounded(value: &str) -> Option<String> {
    let len = value.encode_utf16().count();
    (1..=MAX_FIELD_CHARS)
        .contains(&len)
        .then(|| value.to_string())
}

/// Like `bounded`, for a purchase identifier: 1 to `MAX_PURCHASE_ID_CHARS`
/// UTF-16 code units
pub fn bounded_purchase_id(value: &str) -> Option<String> {
    let len = value.encode_utf16().count();
    (1..=MAX_PURCHASE_ID_CHARS)
        .contains(&len)
        .then(|| value.to_string())
}

/// The event types the SDK produces
pub mod event_type {
    pub const FLOW_STARTED: &str = "flow_started";
    pub const SCREEN_VIEWED: &str = "screen_viewed";
    pub const ACTION_TAPPED: &str = "action_tapped";
    pub const FLOW_COMPLETED: &str = "flow_completed";
    pub const FLOW_DISMISSED: &str = "flow_dismissed";
    pub const PAYWALL_IMPRESSION: &str = "paywall_impression";
    pub const PAYWALL_ACTION_TAPPED: &str = "paywall_action_tapped";
    pub const PURCHASE_RESULT: &str = "purchase_result";
    pub const PAYWALL_CLOSED: &str = "paywall_closed";
    pub const IDENTIFY: &str = "identify";
    pub const ASSIGNMENT: &str = "assignment";
    pub const ANSWER_SELECTED: &str = "answer_selected";

    pub const FLOW_EVENTS: &[&str] = &[
        FLOW_STARTED,
        SCREEN_VIEWED,
        ACTION_TAPPED,
        FLOW_COMPLETED,
        FLOW_DISMISSED,
    ];
    pub const PAYWALL_EVENTS: &[&str] = &[
        PAYWALL_IMPRESSION,
        PAYWALL_ACTION_TAPPED,
        PURCHASE_RESULT,
        PAYWALL_CLOSED,
    ];
    /// Events that end a user's run through a flow or paywall. Buffering one
    /// makes the next flush due, so the data leaves the device while the app is
    /// likely still alive
    pub const TERMINAL_EVENTS: &[&str] = &[
        PURCHASE_RESULT,
        PAYWALL_CLOSED,
        FLOW_COMPLETED,
        FLOW_DISMISSED,
    ];
}

/// One analytics event. Optional fields are omitted from the wire when unset.
/// Prices and free text have no field here on purpose
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct SdkEvent {
    pub event_id: String,
    pub event_type: String,
    pub occurred_at: String,
    /// Empty on `answer_selected`, which carries no identity, and then omitted
    #[serde(skip_serializing_if = "String::is_empty")]
    pub anonymous_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub user_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub presentation_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub platform: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub os_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sdk_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app_version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub app_build: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub network_type: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub timezone: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub locale: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub utm_source: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub utm_medium: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub utm_campaign: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub placement_flag: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub variation_key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub experiment_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub flow_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub flow_version: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub screen_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub action_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub package_key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub purchase_result: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub entry_source: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paywall_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub paywall_version: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub product_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub transaction_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub properties: Option<serde_json::Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub option_ids: Option<Vec<String>>,
}

impl SdkEvent {
    /// A new event stamped with a fresh id and the current UTC time
    pub fn new(event_type: &str, anonymous_id: &str) -> Self {
        Self {
            event_id: Uuid::new_v4().to_string(),
            event_type: event_type.to_string(),
            occurred_at: OffsetDateTime::now_utc()
                .format(&Rfc3339)
                .unwrap_or_default(),
            anonymous_id: anonymous_id.to_string(),
            ..Self::default()
        }
    }
}

/// The request body of one batch
#[derive(Debug, Serialize)]
pub struct EventBatch<'a> {
    pub schema_version: u32,
    pub events: &'a [SdkEvent],
}
