use serde::{Deserialize, Serialize};

use super::rule::TargetingRule;
use super::variation::Variation;

/// One feature flag inside the snapshot. Outer fields use camelCase
/// (`isPaused`, `offVariation`) to match the server's snapshot format
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Flag {
    pub key: String,
    #[serde(rename = "type")]
    pub r#type: FlagType,
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(rename = "isPaused", default)]
    pub is_paused: bool,
    #[serde(default)]
    pub variations: Vec<Variation>,
    #[serde(rename = "offVariation", default)]
    pub off_variation: Option<String>,
    #[serde(rename = "fallthroughVariation", default)]
    pub fallthrough_variation: Option<String>,
    #[serde(rename = "targetingRules", default)]
    pub targeting_rules: Vec<TargetingRule>,
    #[serde(default)]
    pub prerequisites: Vec<Prerequisite>,
    #[serde(default)]
    pub experiment: Option<serde_json::Value>,
}

/// The experiment a placement flag runs, as the platform snapshot names it. A
/// user is in the test only when `rule_id` matched and served one of
/// `arm_variation_keys`. Everyone else who sees an arm's paywall, for example
/// through the fallthrough, is outside the test
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct FlagExperiment {
    pub id: String,
    #[serde(rename = "ruleId")]
    pub rule_id: String,
    #[serde(rename = "armVariationKeys")]
    pub arm_variation_keys: Vec<String>,
}

impl Flag {
    /// The experiment this flag runs, when the snapshot carries one in a shape
    /// this build reads. `experiment` stays raw JSON on the wire struct, so any
    /// other shape reads as no experiment and never fails the snapshot
    pub fn experiment_info(&self) -> Option<FlagExperiment> {
        self.experiment
            .as_ref()
            .and_then(|value| serde_json::from_value(value.clone()).ok())
    }
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum FlagType {
    #[serde(rename = "BOOL")]
    Bool,
    #[serde(rename = "STRING")]
    String,
    #[serde(rename = "NUMBER")]
    Number,
    #[serde(rename = "JSON")]
    Json,
    #[serde(rename = "STRING_LIST")]
    StringList,
    #[serde(rename = "NUMBER_LIST")]
    NumberList,
    /// A flag type this SDK build does not understand. A newer server can add a
    /// flag type without a schema bump, so an unknown type is retained rather
    /// than rejecting the snapshot, and fails closed: `RequestedType::matches`
    /// never matches it, so every getter returns the caller default
    #[serde(other)]
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Prerequisite {
    #[serde(rename = "flagKey")]
    pub flag_key: String,
    pub variation: String,
}
