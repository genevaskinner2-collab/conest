// flutter_rust_bridge 2.x expands its attributes through the internal
// `frb_expand` cfg. Rust's check-cfg lint cannot see that macro-owned name.
#![allow(unexpected_cfgs)]

#[cfg(target_os = "android")]
mod android_context;
mod api;
#[cfg(any(target_os = "android", target_os = "linux", target_os = "windows"))]
mod audio;
#[cfg(target_os = "linux")]
mod audio_pulse;
pub mod beam;
mod crash;
#[cfg(any(target_os = "linux", target_os = "windows"))]
mod ble;
#[cfg(any(target_os = "linux", target_os = "windows"))]
mod desktop_camera;
mod ffi;
mod accounting;
mod adaptation;
mod authority;
mod block_schedule;
mod cache_inventory;
mod cable;
mod contacts;
mod conversation;
mod conversation_cache;
mod conversation_outbox;
mod conversation_parked;
mod conversation_read_queue;
mod conversation_restore;
mod conversation_import;
mod conversation_transfer;
mod conversation_direct;
mod conversation_attachment_offer;
mod conversation_download;
mod conversation_album;
mod conversation_attachment_cancel;
mod conversation_attachment_manual;
mod conversation_attachment_restore;
mod conversation_attachment_send;
mod conversation_attachment_journal;
mod conversation_attachment_live;
mod conversation_rewrite;
mod conversation_ordered_read;
mod conversation_text_retry;
mod conversation_broadcast;
mod conversation_json;
mod conversation_preferences;
mod delivery_routes;
mod departure;
mod discord;
mod forwarding;
mod group_schedule;
mod history;
mod history_index;
pub mod link;
pub mod matrix;
mod holder_plan;
mod mesh;
mod owner_projection;
mod providers;
mod quota;
mod receipts;
mod route_evidence;
mod route_lifecycle;
mod saved_recovery;
mod scheduled;
mod settings;
mod signed_accounts;
pub mod ratchet;
mod signing;
mod sync_policy;
mod telegram;
pub mod tor;
pub mod transfer;
mod vault;
mod vault_validation;
#[cfg(any(target_os = "linux", target_os = "windows"))]
mod voice_recording;

pub use api::*;

/// Offline qualification binds the mapped image to the build inputs.
/// Normal application builds carry no local revision information.
#[unsafe(no_mangle)]
pub extern "C" fn conest_build_identity_v1(index: u32) -> u8 {
    identity_byte(option_env!("CONEST_BUILD_ID"), conest_core::BUILD_ID, index)
}

fn identity_byte(native: Option<&str>, core: Option<&str>, index: u32) -> u8 {
    native
        .filter(|id| Some(*id) == core)
        .and_then(|id| id.as_bytes().get(index as usize).copied())
        .unwrap_or_default()
}

#[cfg(test)]
mod build_identity_tests {
    use super::identity_byte;

    #[test]
    fn qualification_requires_both_crates_from_the_same_inputs() {
        let id = Some("de12");
        assert_eq!(identity_byte(id, id, 1), b'e');
        assert_eq!(identity_byte(id, id, 4), 0);
        assert_eq!(identity_byte(id, Some("de11"), 1), 0);
        assert_eq!(identity_byte(id, None, 1), 0);
        assert_eq!(identity_byte(None, id, 1), 0);
        assert_eq!(identity_byte(None, None, 1), 0);
    }
}
