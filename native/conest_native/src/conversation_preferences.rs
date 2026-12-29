use conest_core::conversation_preferences as policy;

/// Bits 0..3 retain persisted settings, bit 4 is effective mute, bit 5
/// dismisses an existing notification and bit 6 requests a vault write.
///
/// # Safety
/// If non-null, `until` is an exclusive, writable i64 for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_chat_preferences_v1(
    bits: u16,
    now: i64,
    previous: i64,
    duration: i64,
    until: *mut i64,
) -> i32 {
    if !until.is_null() && !until.is_aligned() {
        return -1;
    }
    let Some(result) = policy::settings(bits, now, previous, duration) else {
        return -1;
    };
    if !until.is_null() {
        // SAFETY: the caller provided an aligned exclusive output word.
        unsafe {
            *until = result.until;
        }
    }
    i32::from(result.flags)
        | (i32::from(result.muted) << 4)
        | (i32::from(result.dismiss) << 5)
        | (i32::from(result.changed) << 6)
}

#[unsafe(no_mangle)]
pub extern "C" fn conest_folder_action_v1(
    event: u8,
    length: i64,
    index: i64,
    destination: i64,
    name_units: i64,
) -> i32 {
    use policy::FolderAction::*;
    match policy::folder_action(event, length, index, destination, name_units) {
        Some(Skip) => 0,
        Some(Create) => 1,
        Some(Update) => 2,
        Some(Delete) => 3,
        Some(Reorder) => 4,
        Some(InvalidName) => 5,
        Some(Missing) => 6,
        None => -1,
    }
}

/// # Safety
/// Caller provides `size` UTF-16 units, `count` initialized terminal
/// offsets and an aligned, disjoint, initialized output of the same count.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_folder_members_v1(
    text: *const u16,
    size: usize,
    ends: *const u32,
    count: usize,
    output: *mut u32,
) -> i32 {
    if size > policy::MAX_UNITS
        || !(1..=policy::MAX_IDS).contains(&count)
        || text.is_null()
        || ends.is_null()
        || output.is_null()
        || !text.is_aligned()
        || !ends.is_aligned()
        || !output.is_aligned()
    {
        return -1;
    }
    // SAFETY: checked dimensions and caller-provided aligned buffers.
    let units = unsafe { std::slice::from_raw_parts(text, size) };
    // SAFETY: the terminal offsets have the supplied count.
    let offsets = unsafe { std::slice::from_raw_parts(ends, count) };
    // SAFETY: caller provides a distinct, exclusive initialized output.
    let rows = unsafe { std::slice::from_raw_parts_mut(output, count) };
    policy::member_ordinals(units, offsets, rows).map_or(-1, |size| size as i32)
}

#[test]
fn actor_inputs_reject_invalid_flags_and_out_of_bound_names() {
    let mut until = 0;
    // SAFETY: an aligned mutable word and then the documented null output.
    unsafe {
        assert_eq!(
            conest_chat_preferences_v1(0x441, 1, i64::MIN, 2, &mut until),
            113
        );
        assert_eq!(until, 3);
        assert_eq!(
            conest_chat_preferences_v1(0x400, 1, i64::MIN, 2, std::ptr::null_mut()),
            -1
        );
    }
    assert_eq!(conest_folder_action_v1(1, 1, 0, -1, 50), 5);
    assert_eq!(conest_folder_action_v1(9, 1, 0, -1, 50), -1);
}
