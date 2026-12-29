#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_profile_batch_v1(flags: u8, pending: u32, active: u8) -> i32 {
    conest_core::conversation_broadcast::profile_batch(flags, pending, active).map_or(-1, i32::from)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_profile_window_v1(
    flags: u8,
    revision: i64,
    first: i64,
    second: i64,
    third: i64,
) -> i32 {
    conest_core::conversation_broadcast::profile_window(flags, revision, [first, second, third])
        .unwrap_or(-1)
}
