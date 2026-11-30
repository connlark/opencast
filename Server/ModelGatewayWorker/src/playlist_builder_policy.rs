//! The playlist builder's block of the analysis policy bundle. Its prompt, tools
//! and limits are the files in `policy/playlist-builder/`, carried as their text
//! so the app parses them as the evaluation harness did.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::analysis_policy::{
    check_feature_entries, google_label, ModelEntry, MAX_TEXT_FIELD_BYTES, OPENAI_GOLDEN_LABEL,
    OPENAI_GOLDEN_MODEL,
};

pub const INSTRUCTION_FILE: &str = include_str!("../policy/playlist-builder/instruction.md");
pub const TOOLS_FILE: &str = include_str!("../policy/playlist-builder/tools.json");
pub const LIMITS_FILE: &str = include_str!("../policy/playlist-builder/limits.json");

pub const POLICY: &str = "playlist_builder_v1";
pub const REVISION: &str = "2026-11-27.1";

/// One default entry per provider, with the thinking level it was qualified
/// at. Both models are listed by the other features too, so they need no card
/// of their own.
pub const MODELS: &[(&str, &str, &str)] = &[
    ("google", "gemini-4-hydrogen", "medium"),
    ("openai", OPENAI_GOLDEN_MODEL, "medium"),
];

/// The app refuses a block that declares any other tool.
pub const TOOL_NAMES: &[&str] = &[
    "list_shows",
    "list_episodes",
    "search_episodes",
    "get_episodes",
    "list_playlists",
    "propose_playlist",
    "propose_smart_playlist",
];

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PlaylistBuilder {
    pub policy: String,
    pub revision: String,
    pub prompt: String,
    /// The tools file's text: a JSON array of declarations.
    pub tools: String,
    /// The limits file's text: a JSON object.
    pub limits: String,
    pub models: Vec<ModelEntry>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub additional_models: Vec<ModelEntry>,
}

/// Every key once and no other: the app refuses a block whose limits name a
/// key it does not know or leave one out.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PlaylistBuilderLimits {
    pub max_turns: u32,
    pub max_tool_calls: u32,
    pub max_request_chars: u32,
    pub max_drafts: u32,
    pub list_shows_about_chars: u32,
    pub list_episodes_default_rows: u32,
    pub list_episodes_max_rows: u32,
    pub search_episodes_default_rows: u32,
    pub search_episodes_max_rows: u32,
    pub snippet_chars: u32,
    pub get_episodes_max_ids: u32,
    pub get_episodes_about_chars: u32,
    pub propose_playlist_max_episodes: u32,
    pub smart_preview_rows: u32,
    pub max_result_chars: u32,
    pub max_output_tokens: u32,
    pub per_call_timeout_seconds: u32,
    pub max_session_input_tokens: u32,
    pub list_shows_page_rows: u32,
    pub list_shows_max_result_chars: u32,
    pub list_playlists_page_rows: u32,
}

/// The limits the builder was qualified with: each is the maximum the app's
/// clamp and the schema allow, so a bundle may only lower one.
pub const LIMIT_MAXIMA: PlaylistBuilderLimits = PlaylistBuilderLimits {
    max_turns: 8,
    max_tool_calls: 9,
    max_request_chars: 500,
    max_drafts: 4,
    list_shows_about_chars: 200,
    list_episodes_default_rows: 50,
    list_episodes_max_rows: 100,
    search_episodes_default_rows: 25,
    search_episodes_max_rows: 50,
    snippet_chars: 200,
    get_episodes_max_ids: 10,
    get_episodes_about_chars: 700,
    propose_playlist_max_episodes: 200,
    smart_preview_rows: 10,
    max_result_chars: 24_000,
    max_output_tokens: 8_192,
    per_call_timeout_seconds: 120,
    max_session_input_tokens: 520_000,
    list_shows_page_rows: 250,
    list_shows_max_result_chars: 100_000,
    list_playlists_page_rows: 50,
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ToolDeclaration {
    name: String,
    description: String,
    parameters: Value,
}

/// Every entry carries the limits' output cap and call timeout, which the app
/// requires; its run budget, every turn's timeout, is read by nothing.
pub fn generate() -> Result<PlaylistBuilder, String> {
    let limits = parse_limits(LIMITS_FILE)?;
    let models = MODELS
        .iter()
        .map(|(provider, model_id, thinking)| {
            let label = match *provider {
                "google" => google_label(model_id)?,
                _ if *model_id == OPENAI_GOLDEN_MODEL => OPENAI_GOLDEN_LABEL,
                _ => return Err(format!("no picker label for {model_id}")),
            };
            Ok(ModelEntry {
                provider: (*provider).to_string(),
                model_id: (*model_id).to_string(),
                label: label.to_string(),
                thinking: (*thinking).to_string(),
                max_output_tokens: limits.max_output_tokens,
                per_call_timeout_seconds: u64::from(limits.per_call_timeout_seconds),
                run_budget_seconds: u64::from(limits.max_turns)
                    * u64::from(limits.per_call_timeout_seconds),
            })
        })
        .collect::<Result<Vec<_>, String>>()?;
    Ok(PlaylistBuilder {
        policy: POLICY.to_string(),
        revision: REVISION.to_string(),
        prompt: INSTRUCTION_FILE.trim().to_string(),
        tools: TOOLS_FILE.trim().to_string(),
        limits: LIMITS_FILE.trim().to_string(),
        models,
        additional_models: Vec::new(),
    })
}

/// The rules the app's `builtPolicy()` applies, so the generator never emits
/// a block the app would hide.
pub fn check(block: &PlaylistBuilder) -> Result<(), String> {
    for (field, value) in [("policy", &block.policy), ("revision", &block.revision)] {
        if !(1..=64).contains(&value.chars().count()) {
            return Err(format!(
                "playlist_builder.{field} must be 1 to 64 characters"
            ));
        }
    }
    for (field, text) in [
        ("prompt", &block.prompt),
        ("tools", &block.tools),
        ("limits", &block.limits),
    ] {
        if text.is_empty() || text.len() > MAX_TEXT_FIELD_BYTES {
            return Err(format!(
                "playlist_builder.{field} must be 1 to {MAX_TEXT_FIELD_BYTES} bytes"
            ));
        }
    }
    check_tools(&block.tools)?;
    let limits = parse_limits(&block.limits)?;
    let (values, maxima) = (limit_values(&limits)?, limit_values(&LIMIT_MAXIMA)?);
    for ((name, value), (_, maximum)) in values.iter().zip(&maxima) {
        if !(1..=*maximum).contains(value) {
            return Err(format!(
                "playlist_builder.limits.{name} must be 1 to {maximum}"
            ));
        }
    }
    check_feature_entries(
        "playlist_builder",
        "models",
        &block.models,
        &block.additional_models,
    )?;
    for entry in block.models.iter().chain(&block.additional_models) {
        if entry.max_output_tokens != limits.max_output_tokens
            || entry.per_call_timeout_seconds != u64::from(limits.per_call_timeout_seconds)
        {
            return Err(format!(
                "playlist_builder entry {} {} must carry the limits' output cap and call timeout",
                entry.provider, entry.model_id
            ));
        }
    }
    Ok(())
}

/// Each limit by name, in name order.
pub fn limit_values(limits: &PlaylistBuilderLimits) -> Result<Vec<(String, u64)>, String> {
    let Value::Object(members) = serde_json::to_value(limits).map_err(|error| error.to_string())?
    else {
        return Err("limits are not an object".to_string());
    };
    members
        .into_iter()
        .map(|(name, value)| {
            value
                .as_u64()
                .map(|value| (name.clone(), value))
                .ok_or_else(|| format!("limit {name} is not a count"))
        })
        .collect()
}

fn parse_limits(text: &str) -> Result<PlaylistBuilderLimits, String> {
    serde_json::from_str(text).map_err(|error| format!("playlist_builder.limits: {error}"))
}

fn check_tools(text: &str) -> Result<(), String> {
    let tools: Vec<ToolDeclaration> =
        serde_json::from_str(text).map_err(|error| format!("playlist_builder.tools: {error}"))?;
    if tools.is_empty() {
        return Err("playlist_builder.tools must declare a tool".to_string());
    }
    let mut seen = Vec::new();
    for tool in &tools {
        if !TOOL_NAMES.contains(&tool.name.as_str()) || seen.contains(&tool.name.as_str()) {
            return Err(format!(
                "playlist_builder.tools declares {}, which is unknown or repeated",
                tool.name
            ));
        }
        seen.push(tool.name.as_str());
        if tool.description.is_empty() || !tool.parameters.is_object() {
            return Err(format!(
                "playlist_builder.tools {} needs a description and an object of parameters",
                tool.name
            ));
        }
    }
    Ok(())
}
