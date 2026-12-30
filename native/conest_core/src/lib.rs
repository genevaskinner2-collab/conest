#![forbid(unsafe_code)]

/// Participates in Cargo's input fingerprint even when a build directory
/// is reused across two locations with different source timestamps.
pub const BUILD_ID: Option<&str> = option_env!("CONEST_BUILD_ID");

pub mod accounting;
pub mod adaptation;
pub mod authority;
pub mod block_schedule;
pub mod cache_inventory;
pub mod cable;
pub mod contacts;
pub mod conversation;
pub mod conversation_cache;
pub mod conversation_outbox;
pub mod conversation_parked;
pub mod conversation_read_queue;
pub mod conversation_restore;
pub mod conversation_import;
pub mod conversation_transfer;
pub mod conversation_direct;
pub mod conversation_attachment_offer;
pub mod conversation_download;
pub mod conversation_album;
pub mod conversation_attachment_cancel;
pub mod conversation_attachment_manual;
pub mod conversation_attachment_restore;
pub mod conversation_attachment_send;
pub mod conversation_rewrite;
pub mod conversation_ordered_read;
pub mod conversation_text_retry;
pub mod conversation_broadcast;
pub mod conversation_json;
pub mod conversation_preferences;
pub mod delivery_routes;
pub mod departure;
pub mod discord;
pub mod forwarding;
pub mod group_schedule;
pub mod history;
pub mod history_index;
pub mod holder_plan;
pub mod mesh;
pub mod owner_projection;
pub mod providers;
pub mod quota;
pub mod receipts;
pub mod route_evidence;
pub mod route_lifecycle;
pub mod saved_recovery;
pub mod scheduled;
pub mod settings;
pub mod signed_accounts;
pub mod sync_policy;
pub mod telegram;
pub mod transfer;
pub mod vault_validation;
