use conest_core::telegram::{
    FILE_CHATS, FileWindows, HISTORY_WINDOW, MAX_CONTACTS, MAX_ROWS, Selection, directory, history,
};

fn packed(plan: Option<Selection>) -> i32 {
    plan.map_or(-1, |s| s.count as i32 | (i32::from(s.more) << 16))
}

fn valid(input: *const i64, rows: usize, out: *mut u32, limit: usize) -> bool {
    (1..=limit).contains(&rows)
        && !input.is_null()
        && input.is_aligned()
        && !out.is_null()
        && out.is_aligned()
}

/// Select one contact page. Bit 16 means more contacts remain.
///
/// # Safety
/// Caller provides separate aligned buffers of the indicated row count
/// for this synchronous call and holds the initialized output exclusively.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_directory_v1(
    actor: i64,
    offset: usize,
    input: *const i64,
    rows: usize,
    out: *mut u32,
) -> i32 {
    if !valid(input, rows, out, MAX_CONTACTS) {
        return -1;
    }
    // SAFETY: checked counts and caller-guaranteed disjoint ranges above.
    unsafe {
        packed(directory(
            actor,
            offset,
            std::slice::from_raw_parts(input, rows),
            std::slice::from_raw_parts_mut(out, rows),
        ))
    }
}

/// Select the live message window. Bit 16 reports eviction of older rows.
///
/// # Safety
/// Caller provides separate aligned buffers of the indicated row count
/// for this synchronous call and holds the initialized output exclusively.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_history_v1(
    input: *const i64,
    rows: usize,
    out: *mut u32,
) -> i32 {
    if !valid(input, rows, out, MAX_ROWS) {
        return -1;
    }
    // SAFETY: checked counts and caller-guaranteed disjoint ranges above.
    unsafe {
        packed(history(
            std::slice::from_raw_parts(input, rows),
            std::slice::from_raw_parts_mut(out, rows),
        ))
    }
}

/// Select the live chat window from cached IDs and raw reply slots.
/// -1 rejects the page, zero means exhausted, otherwise the low word
/// gives the new count, bit 16 reports eviction and bit 17 a partial page.
///
/// # Safety
/// Caller provides separate aligned buffers of `rows` initialized IDs and
/// output indices held exclusively throughout this call, or null for zero.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_history_page_v1(
    input: *const i64,
    rows: usize,
    cached: usize,
    requested: usize,
    refresh: u8,
    out: *mut u32,
) -> i32 {
    if refresh > 1 {
        return -1;
    }
    let (ids, indices) = if rows == 0 {
        (&[][..], &mut [][..])
    } else {
        if !valid(input, rows, out, MAX_ROWS) {
            return -1;
        }
        // SAFETY: bounded and aligned, disjoint slices guaranteed by caller.
        unsafe {
            (
                std::slice::from_raw_parts(input, rows),
                std::slice::from_raw_parts_mut(out, rows),
            )
        }
    };
    conest_core::telegram::history_page(ids, cached, requested, refresh != 0, indices)
        .map_or(-1, |page| {
            packed(Some(page.window)) | (i32::from(!page.valid) << 17)
        })
}

/// Pass -1 for a history page or the TDLib continuation for a pinned
/// search. Returns -1 on invalid input, else next cursor with bit 53 set
/// when the first row repeats the previous history anchor.
///
/// # Safety
/// Caller provides an aligned array of rows initialized IDs for this call.
/// The input may be null for an empty page.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_cursor_v1(
    before: i64,
    continuation: i64,
    input: *const i64,
    rows: usize,
) -> i64 {
    if rows > 100 || continuation < -1 {
        return -1;
    }
    let ids = if rows == 0 {
        &[]
    } else {
        if input.is_null() || !input.is_aligned() {
            return -1;
        }
        // SAFETY: count bounded above and caller guarantees valid input.
        unsafe { std::slice::from_raw_parts(input, rows) }
    };
    conest_core::telegram::cursor(before, (continuation >= 0).then_some(continuation), ids)
        .map_or(-1, |(skip, next)| next | (i64::from(skip) << 53))
}

/// Validate and coalesce spoiler ranges in place. A negative result means
/// the caller must conceal the entire text.
///
/// # Safety
/// Caller provides a separate readable UTF-16 input and exclusive aligned
/// range buffer of two initialized u32 values per span through return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_spoilers_v1(
    text: *const u16,
    units: usize,
    ranges: *mut u32,
    count: usize,
) -> i32 {
    if !(1..=20_000).contains(&units)
        || !(1..=256).contains(&count)
        || text.is_null()
        || !text.is_aligned()
        || ranges.is_null()
        || !ranges.is_aligned()
    {
        return -1;
    }
    // SAFETY: bounded and aligned, disjoint buffers guaranteed by caller.
    let text = unsafe { std::slice::from_raw_parts(text, units) };
    let spans = unsafe { std::slice::from_raw_parts_mut(ranges.cast::<[u32; 2]>(), count) };
    conest_core::telegram::spoilers(text, spans).map_or(-1, |n| n as i32)
}

/// Construct hidden text entities in place from reviewed section lengths.
///
/// # Safety
/// Caller provides a separate readable UTF-16 input and exclusive aligned
/// section buffer of initialized u32 lengths throughout this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_spoiler_create_v1(
    text: *const u16,
    units: usize,
    sections: *mut u32,
    count: usize,
) -> i32 {
    if !(1..=4096).contains(&units)
        || !(3..=17).contains(&count)
        || text.is_null()
        || !text.is_aligned()
        || sections.is_null()
        || !sections.is_aligned()
    {
        return -1;
    }
    // SAFETY: bounded and aligned, disjoint buffers guaranteed by caller.
    let text = unsafe { std::slice::from_raw_parts(text, units) };
    let parts = unsafe { std::slice::from_raw_parts_mut(sections, count) };
    conest_core::telegram::spoiler_create(text, parts).map_or(-1, |n| n as i32)
}

/// Allocate one isolate-owned, login-local index.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_files_new_v1() -> *mut FileWindows {
    Box::into_raw(Box::default())
}

/// # Safety
/// Caller owns the only live handle, created by conest_telegram_files_new_v1.
/// Never use the handle again after this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_files_free_v1(handle: *mut FileWindows) {
    if !handle.is_null() {
        // SAFETY: sole owner surrenders the allocation.
        unsafe { drop(Box::from_raw(handle)) };
    }
}

/// A zero mode replaces all file IDs in one chat. Bits 0 and 1 designate
/// an individual old and new ID, respectively. Unknown modes are rejected.
///
/// # Safety
/// Caller holds the live index exclusively, with a separate readable
/// aligned input of length rows for whole-window replacements.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_files_replace_v1(
    handle: *mut FileWindows,
    chat: i64,
    mode: u8,
    old: i64,
    new: i64,
    input: *const i64,
    rows: usize,
) -> u8 {
    if handle.is_null() || !handle.is_aligned() || mode > 3 || rows > HISTORY_WINDOW {
        return 0;
    }
    // SAFETY: caller provides one live, exclusively borrowed index.
    let index = unsafe { &mut *handle };
    if mode != 0 {
        return u8::from(
            rows == 0
                && index.change(
                    chat,
                    (mode & 1 != 0).then_some(old),
                    (mode & 2 != 0).then_some(new),
                ),
        );
    }
    if rows == 0 {
        return u8::from(index.replace(chat, &[]));
    }
    if input.is_null() || !input.is_aligned() {
        return 0;
    }
    // SAFETY: checked count and alignment, caller guarantees readable input.
    u8::from(index.replace(chat, unsafe { std::slice::from_raw_parts(input, rows) }))
}

/// Query a file ID, or select all file-bearing chats on login retirement.
///
/// # Safety
/// Caller exclusively owns the index and a separate aligned output buffer
/// of capacity i64 values throughout this synchronous lookup.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_files_lookup_v1(
    handle: *const FileWindows,
    file: i64,
    all: u8,
    out: *mut i64,
    capacity: usize,
) -> i32 {
    if handle.is_null()
        || !handle.is_aligned()
        || all > 1
        || out.is_null()
        || !out.is_aligned()
        || !(1..=FILE_CHATS).contains(&capacity)
    {
        return -1;
    }
    // SAFETY: validated count and alignment, buffers disjoint by contract.
    let index = unsafe { &*handle };
    let output = unsafe { std::slice::from_raw_parts_mut(out, capacity) };
    index
        .lookup((all == 0).then_some(file), output)
        .map_or(-1, |n| n as i32)
}

/// Return visible slots in the low word and the exact anchor in the high word.
///
/// # Safety
/// Caller provides an aligned array of three i64 values per row through return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_context_v1(
    chat: i64,
    anchor: i64,
    input: *const i64,
    rows: usize,
) -> i64 {
    if !(1..=31).contains(&rows) || input.is_null() || !input.is_aligned() {
        return -1;
    }
    // SAFETY: bounded length and caller's valid triple array.
    let items = unsafe { std::slice::from_raw_parts(input.cast::<[i64; 3]>(), rows) };
    conest_core::telegram::context(chat, anchor, items)
        .map_or(-1, |(visible, at)| i64::from(visible) | ((at as i64) << 32))
}

/// Return visible slots and the first incoming slot after the read marker.
/// Each row is chat, message and suppression flags, with bit 3 for outgoing.
///
/// # Safety
/// Caller provides an aligned array of three i64 values per row through return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_unread_context_v1(
    chat: i64,
    marker: i64,
    input: *const i64,
    rows: usize,
) -> i64 {
    if !(1..=31).contains(&rows) || input.is_null() || !input.is_aligned() {
        return -1;
    }
    // SAFETY: bounded length and caller's valid triple array.
    let items = unsafe { std::slice::from_raw_parts(input.cast::<[i64; 3]>(), rows) };
    conest_core::telegram::unread_context(chat, marker, items)
        .map_or(-1, |(visible, at)| i64::from(visible) | ((at as i64) << 32))
}

/// Validate the selected day's last searchable second or a returned row.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_date_context_v1(
    start: i64,
    next: i64,
    now: i64,
    message_time: i64,
) -> i64 {
    conest_core::telegram::date_context(start, next, now, message_time)
}

/// Check the visible history row against a fresh TDLib lookup.
///
/// # Safety
/// Caller provides two consecutive initialized rows of eight i64 values
/// aligned and readable throughout this synchronous call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_history_media_v1(input: *const i64, words: usize) -> u8 {
    // SAFETY: identical input contract.
    unsafe { history_media(input, words, conest_core::telegram::history_media) }
}

/// Include voice notes and audio in the visible history check.
///
/// # Safety
/// Caller provides two consecutive initialized rows of eight i64 values
/// aligned and readable throughout this synchronous call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_history_media_v2(input: *const i64, words: usize) -> u8 {
    // SAFETY: identical input contract.
    unsafe { history_media(input, words, conest_core::telegram::history_media_v2) }
}

/// Include saveable documents in the visible history check.
///
/// # Safety
/// Caller provides two consecutive initialized rows of eight i64 values
/// aligned and readable throughout this synchronous call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_history_media_v3(input: *const i64, words: usize) -> u8 {
    // SAFETY: identical input contract.
    unsafe { history_media(input, words, conest_core::telegram::history_media_v3) }
}

unsafe fn history_media(
    input: *const i64,
    words: usize,
    check: fn(&[i64; 8], &[i64; 8]) -> bool,
) -> u8 {
    if words != 16 || input.is_null() || !input.is_aligned() {
        return 0;
    }
    // SAFETY: checked length and alignment and caller guarantees valid words.
    let rows = unsafe { &*input.cast::<[[i64; 8]; 2]>() };
    u8::from(check(&rows[0], &rows[1]))
}

/// Only an already pending read may consume a transient network recovery.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_recovery_v1(state: u8, event: u8, elapsed_ms: u32) -> u8 {
    conest_core::telegram::recovery(state, event, elapsed_ms)
}

/// A null target mask orders a complete dialog list. Otherwise select
/// destinations. Bit 16 identifies ties for compatibility ordering.
///
/// # Safety
/// Caller provides distinct, initialized, aligned buffers with the
/// indicated row count and exclusive access to the output for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_dialogs_v1(
    keys: *const i64,
    targets: *const u8,
    rows: usize,
    out: *mut u32,
) -> i32 {
    use conest_core::telegram::{MAX_CHATS, dialogs};
    if !valid(keys, rows, out, MAX_CHATS) {
        return -1;
    }
    // SAFETY: bounded length and caller's valid independent arrays.
    unsafe {
        let flags = if targets.is_null() {
            None
        } else {
            Some(std::slice::from_raw_parts(targets, rows))
        };
        let result = dialogs(
            std::slice::from_raw_parts(keys, rows),
            flags,
            std::slice::from_raw_parts_mut(out, rows),
        );
        result.map_or(-1, |r| r.count as i32 | (i32::from(r.ties) << 16))
    }
}

/// Verify two failed outgoing message identities. Does not allow a retry.
///
/// # Safety
/// Caller provides 19 aligned, initialized, readable i64 words for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_failed_row_v1(input: *const i64, words: usize) -> u8 {
    if words != 19 || input.is_null() || !input.is_aligned() {
        return 0;
    }
    // SAFETY: count and alignment checked, initialized storage supplied by caller.
    let row = unsafe { &*input.cast::<[i64; 19]>() };
    u8::from(conest_core::telegram::failed_row(row))
}

/// Verify two message identities and a server retry decision.
///
/// # Safety
/// Caller provides 21 aligned, initialized, readable i64 words for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_retry_v1(input: *const i64, words: usize) -> u8 {
    if words != 21 || input.is_null() || !input.is_aligned() {
        return 0;
    }
    // SAFETY: count and alignment checked, initialized storage supplied by caller.
    let row = unsafe { &*input.cast::<[i64; 21]>() };
    u8::from(conest_core::telegram::retry(row))
}

/// Plan a complete TDLib position snapshot or a single list delta.
///
/// # Safety
/// Caller provides a readable, aligned input of three i64 words per row
/// and a separate, exclusive byte per row in the output, for both sets.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_positions_v1(
    input: *const i64,
    prior: usize,
    next: usize,
    replace: u8,
    out: *mut u8,
) -> i32 {
    use conest_core::telegram::{MAX_POSITIONS, positions};
    if prior > MAX_POSITIONS
        || next > MAX_POSITIONS
        || prior + next == 0
        || replace > 1
        || input.is_null()
        || !input.is_aligned()
        || out.is_null()
    {
        return -1;
    }
    // SAFETY: lengths and alignment checked, independent buffers per contract.
    let (old, fresh, actions) = unsafe {
        let total = prior + next;
        let rows = std::slice::from_raw_parts(input.cast::<[i64; 3]>(), total);
        let (old, fresh) = rows.split_at(prior);
        (old, fresh, std::slice::from_raw_parts_mut(out, total))
    };
    positions(old, fresh, replace == 1, actions).map_or(-1, |n| n as i32)
}

/// Check the old and resumed composer, without copying private text.
///
/// # Safety
/// Caller provides ten initialized, readable, aligned i64 values for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_draft_resume_v1(input: *const i64, words: usize) -> u8 {
    if words != 10 || input.is_null() || !input.is_aligned() {
        return 0;
    }
    // SAFETY: count and alignment checked, initialized storage supplied by caller.
    let row = unsafe { &*input.cast::<[i64; 10]>() };
    u8::from(conest_core::telegram::draft_resume(row))
}

/// Select rows in one already ordered dialog list.
///
/// # Safety
/// Caller provides distinct, initialized, aligned buffers with the
/// indicated row count and exclusive access to the output for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_dialog_filter_v1(
    input: *const u8,
    rows: usize,
    filter: u8,
    out: *mut u16,
) -> i32 {
    use conest_core::telegram::{MAX_CHATS, dialog_filter};
    if input.is_null() || out.is_null() || !out.is_aligned() || !(1..=MAX_CHATS).contains(&rows) {
        return -1;
    }
    // SAFETY: disjoint arrays as promised above; count checked before slicing.
    unsafe {
        dialog_filter(
            std::slice::from_raw_parts(input, rows),
            filter,
            std::slice::from_raw_parts_mut(out, rows),
        )
        .map_or(-1, |count| count as i32)
    }
}

/// Select available standard emoji using login-local indices.
///
/// # Safety
/// Caller provides disjoint aligned arrays of 2 * rows initialized input
/// words and rows initialized writable output words, exclusively for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_reactions_v1(
    input: *const u16,
    rows: usize,
    can_add: u8,
    out: *mut u16,
) -> i32 {
    if rows == 0
        || rows > 288
        || can_add > 1
        || input.is_null()
        || out.is_null()
        || !input.is_aligned()
        || !out.is_aligned()
    {
        return -1;
    }
    // SAFETY: count bounded above and buffers valid by caller contract.
    unsafe {
        conest_core::telegram::reactions(
            std::slice::from_raw_parts(input.cast::<[u16; 2]>(), rows),
            can_add == 1,
            std::slice::from_raw_parts_mut(out, rows),
        )
        .map_or(-1, |n| n as i32)
    }
}

/// Validate all album inputs or corresponding outgoing messages.
///
/// # Safety
/// Caller provides six aligned initialized i64 values per photo through return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_photo_album_v1(
    input: *const i64,
    rows: usize,
    response: u8,
) -> i32 {
    if input.is_null() || !input.is_aligned() || !(2..=10).contains(&rows) || response > 1 {
        return 0;
    }
    // SAFETY: checked count and alignment. Caller guarantees readable rows.
    let values = unsafe { std::slice::from_raw_parts(input.cast::<[i64; 6]>(), rows) };
    conest_core::telegram::photo_album(values, response == 1) as i32
}

/// Reconcile a send result and a possible early delivery update.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_delivery_v1(
    destination: i64,
    chat: i64,
    local_id: i64,
    outgoing_message: u8,
    state: u8,
    early: u8,
) -> i32 {
    conest_core::telegram::delivery(
        destination,
        chat,
        local_id,
        outgoing_message == 1,
        state,
        early,
    ) as i32
}

/// Decide how to reconcile one TDLib preview or send update.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_message_update_v1(
    kind: u8,
    destination: i64,
    chat: i64,
    id: i64,
    local_id: i64,
    state: u8,
    context: u8,
) -> u8 {
    conest_core::telegram::message_update(kind, destination, chat, id, local_id, state, context)
}

/// Plan one permanent TDLib deletion. Returns the new preview action.
///
/// # Safety
/// Caller provides an aligned, initialized, exclusively held buffer of
/// `rows + count` IDs and a separate writable buffer of `rows` actions.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_deletions_v1(
    input: *mut i64,
    rows: usize,
    count: usize,
    preview: i64,
    notices: u8,
    out: *mut u8,
) -> i32 {
    if rows > HISTORY_WINDOW
        || !(1..=conest_core::telegram::DELETION_BATCH).contains(&count)
        || notices > 1
        || input.is_null()
        || !input.is_aligned()
        || out.is_null()
    {
        return -1;
    }
    // SAFETY: checked counts and caller-guaranteed ranges above.
    let (keys, ids, actions) = unsafe {
        let (keys, ids) = std::slice::from_raw_parts_mut(input, rows + count).split_at_mut(rows);
        (keys, ids, std::slice::from_raw_parts_mut(out, rows))
    };
    conest_core::telegram::deletions(keys, ids, preview, notices == 1, actions)
        .map_or(-1, i32::from)
}

/// Current Telegram content movement permissions.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_content_v1(flags: u8) -> u8 {
    conest_core::telegram::content_access(flags)
}

/// Return the victim row or -1 for an invalid cache snapshot.
///
/// # Safety
/// Caller provides a readable, aligned input of three i64 values per row
/// for this synchronous call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_eviction_v1(input: *const i64, rows: usize) -> i32 {
    use conest_core::telegram::{MAX_CHATS, eviction};
    if input.is_null() || !input.is_aligned() || !(1..=MAX_CHATS).contains(&rows) {
        return -1;
    }
    // SAFETY: checked count, alignment and caller-guaranteed extent.
    let rows = unsafe { std::slice::from_raw_parts(input.cast::<[i64; 3]>(), rows) };
    eviction(rows).map_or(-1, |i| i as i32)
}

/// Order scheduled messages and project time editing eligibility.
///
/// # Safety
/// Caller provides a readable, aligned input of three i64 values per row and
/// a disjoint, aligned, initialized output of one u32 per row exclusively.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_schedule_v1(
    input: *const i64,
    rows: usize,
    now: i64,
    out: *mut u32,
) -> i32 {
    use conest_core::telegram::{MAX_SCHEDULED, schedule};
    if !valid(input, rows, out, MAX_SCHEDULED) {
        return -1;
    }
    // SAFETY: checked counts and caller-guaranteed ranges.
    unsafe {
        schedule(
            std::slice::from_raw_parts(input.cast::<[i64; 3]>(), rows),
            now,
            std::slice::from_raw_parts_mut(out, rows),
        )
        .map_or(-1, |n| n as i32)
    }
}

/// Next step for a selected schedule and its fresh TDLib counterpart.
///
/// # Safety
/// Caller provides 21 aligned, initialized, readable i64 words for the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_schedule_action_v1(input: *const i64, words: usize) -> u8 {
    if words != 21 || input.is_null() || !input.is_aligned() {
        return 0;
    }
    // SAFETY: count and alignment checked, initialized storage supplied by caller.
    let row = unsafe { &*input.cast::<[i64; 21]>() };
    conest_core::telegram::schedule_action(row)
}

/// Current group identity and settings for a reviewed Telegram post.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_reviewed_group_v1(
    expected: i64,
    found: i64,
    kind: u8,
    actual: u8,
    role: u8,
    evidence: u16,
) -> u8 {
    u8::from(conest_core::telegram::reviewed_group(
        expected, found, kind, actual, role, evidence,
    ))
}

/// Effective TDLib composer and reaction permissions.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_posting_v1(
    defaults: u8,
    role: u8,
    personal: u8,
    channel: u8,
    publisher: u8,
) -> u8 {
    if channel > 1 || publisher > 1 {
        return 0;
    }
    conest_core::telegram::posting(defaults, role, personal, channel == 1, publisher == 1)
}

/// Video notes have a separate Telegram permission from voice and video.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_posting_v2(
    defaults: u16,
    role: u8,
    personal: u16,
    channel: u8,
    publisher: u8,
) -> u16 {
    if channel > 1 || publisher > 1 {
        return 0;
    }
    conest_core::telegram::posting_v2(defaults, role, personal, channel == 1, publisher == 1)
}

/// Validate the complete question and options without retaining user text.
///
/// # Safety
/// Caller provides a readable, aligned buffer of UTF-16 words through return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_poll_create_v1(
    input: *const u16,
    units: usize,
    limit: usize,
) -> u8 {
    if !(6..=conest_core::telegram::MAX_POLL_INPUT).contains(&units)
        || input.is_null()
        || !input.is_aligned()
    {
        return 0;
    }
    // SAFETY: checked count and alignment, caller guarantees valid words.
    let fields = unsafe { std::slice::from_raw_parts(input, units) };
    u8::from(conest_core::telegram::poll_create(fields, limit))
}

/// Validate poll display order and return vote and results visibility bits.
///
/// # Safety
/// Caller provides a readable buffer of two bytes per option through return.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_poll_v1(
    input: *const u8,
    rows: usize,
    flags: u8,
    close: i64,
    now: i64,
) -> i32 {
    if !(2..=64).contains(&rows) || input.is_null() {
        return -1;
    }
    // SAFETY: u8 alignment and bounded row count, caller guarantees length.
    let items = unsafe { std::slice::from_raw_parts(input.cast::<[u8; 2]>(), rows) };
    conest_core::telegram::poll(items, flags, close, now).map_or(-1, i32::from)
}

/// The upper bits carry the updated marker. Low bits are 0 hidden, 1 sent, 2 read.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_outbox_v1(
    prior: i64,
    marker: i64,
    message: i64,
    flags: u8,
) -> i64 {
    let (next, status) = conest_core::telegram::outbox(prior, marker, message, flags);
    (next << 2) | i64::from(status)
}

/// Return the number of bytes occupied by a packed Telegram voice waveform.
///
/// # Safety
/// Caller provides a readable count-byte input and a separate initialized
/// output of at least capacity bytes, exclusively held through this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_waveform_v1(
    input: *const u8,
    count: usize,
    out: *mut u8,
    capacity: usize,
) -> i32 {
    use conest_core::telegram::{MAX_AMPLITUDES, WAVEFORM_BYTES, waveform};
    if count > MAX_AMPLITUDES || capacity != WAVEFORM_BYTES || input.is_null() || out.is_null() {
        return -1;
    }
    // SAFETY: bounded lengths with separate buffers supplied by the caller.
    unsafe {
        waveform(
            std::slice::from_raw_parts(input, count),
            std::slice::from_raw_parts_mut(out, capacity),
        )
        .map_or(-1, |n| n as i32)
    }
}

/// Select the first incoming row after an exact inbox marker.
///
/// # Safety
/// Caller provides aligned initialized read-only buffers for all rows
/// of the descending history page throughout this synchronous call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_unread_v1(
    marker: i64,
    ids: *const i64,
    outgoing: *const u8,
    rows: usize,
) -> i32 {
    use conest_core::telegram::{MAX_UNREAD_ROWS, Unread, unread};
    if ids.is_null()
        || !ids.is_aligned()
        || outgoing.is_null()
        || !(1..=MAX_UNREAD_ROWS).contains(&rows)
    {
        return -1;
    }
    // SAFETY: bounded by MAX_UNREAD_ROWS with caller-owned input buffers.
    let plan = unsafe {
        unread(
            marker,
            std::slice::from_raw_parts(ids, rows),
            std::slice::from_raw_parts(outgoing, rows),
        )
    };
    match plan {
        Unread::Invalid => -1,
        Unread::Older => -2,
        Unread::Missing => -3,
        Unread::NoIncoming => -4,
        Unread::Candidate(index) => index as i32,
    }
}

/// Return the current session first, followed by remote devices.
///
/// # Safety
/// Caller provides a read-only buffer of rows * 3 aligned i64 values
/// and a separate exclusive initialized buffer of rows u32 indices.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_sessions_v1(
    input: *const i64,
    rows: usize,
    out: *mut u32,
) -> i32 {
    use conest_core::telegram::{MAX_SESSIONS, sessions};
    if !valid(input, rows, out, MAX_SESSIONS) {
        return -1;
    }
    // SAFETY: [i64; 3] uses three contiguous i64 values per caller row.
    unsafe {
        sessions(
            std::slice::from_raw_parts(input.cast::<[i64; 3]>(), rows),
            std::slice::from_raw_parts_mut(out, rows),
        )
        .map_or(-1, |n| n as i32)
    }
}

/// Project an unread summary. A missing marker is represented by -1,
/// which is distinct from an explicit zero read boundary.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_inbox_v1(
    prior: i64,
    floor: i64,
    current: u8,
    next: i64,
    marker: i64,
) -> i32 {
    if floor < -1 || current > 1 || (current == 1 && floor == -1) || marker < -1 {
        return 0;
    }
    conest_core::telegram::inbox(
        prior,
        (floor >= 0).then_some(floor),
        current == 1,
        next,
        (marker >= 0).then_some(marker),
    ) as i32
}

/// The current TDLib snapshot or a single scoped unread activity update.
/// Missing fields are -1. Message updates require a positive message ID.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_activity_v1(
    prior: i64,
    event: u8,
    message: i64,
    mentions: i64,
    reactions: i64,
    marked: i64,
) -> i64 {
    conest_core::telegram::activity(prior, event, message, mentions, reactions, marked)
}

/// Validate reviewed contact IDs and map partial failures back to rows.
///
/// # Safety
/// Caller provides aligned input and writable initialized output buffers
/// for rows values. Failed IDs are readable for failed_rows values, or
/// null only when failed_rows is zero. All buffers remain disjoint.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_invites_v1(
    actor: i64,
    input: *const i64,
    rows: usize,
    failed: *const i64,
    failed_rows: usize,
    out: *mut u32,
) -> i32 {
    use conest_core::telegram::invites;
    if !valid(input, rows, out, MAX_CONTACTS)
        || failed_rows > rows
        || (failed_rows != 0 && (failed.is_null() || !failed.is_aligned()))
    {
        return -1;
    }
    // SAFETY: bounded counts, alignment and caller-owned disjoint ranges.
    unsafe {
        let failures = if failed_rows == 0 {
            &[]
        } else {
            std::slice::from_raw_parts(failed, failed_rows)
        };
        invites(
            actor,
            std::slice::from_raw_parts(input, rows),
            failures,
            std::slice::from_raw_parts_mut(out, rows),
        )
        .map_or(-1, |n| n as i32)
    }
}

/// Return an outbound envelope boundary mask, or -1 for invalid metadata.
///
/// # Safety
/// Caller provides an aligned array of `rows` initialized event lengths
/// that remains readable throughout the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_bridge_batches_v1(
    input: *const u32,
    rows: usize,
    limit: usize,
    budget: u32,
) -> i64 {
    use conest_core::telegram::{BRIDGE_BATCH, bridge_batches};
    if !(1..=BRIDGE_BATCH).contains(&rows) || input.is_null() || !input.is_aligned() {
        return -1;
    }
    // SAFETY: bounded length and caller-owned initialized sizes.
    let lengths = unsafe { std::slice::from_raw_parts(input, rows) };
    bridge_batches(lengths, limit, budget).unwrap_or(-1)
}

/// Return ordered bridge indices plus unread flags. The four leading words
/// report admissions, optional one-based title and saved sources, and late
/// incoming delivery. A count of -1 uses explicit per-row unread bits.
///
/// # Safety
/// Caller provides rows * 4 aligned i64 values and a disjoint, exclusively
/// writable buffer of rows + 4 initialized u32 values throughout the call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_bridge_v1(
    input: *const i64,
    rows: usize,
    retained: usize,
    legacy_unread: i64,
    out: *mut u32,
) -> i32 {
    use conest_core::telegram::{BRIDGE_BATCH, BRIDGE_HEADER, BRIDGE_WINDOW, bridge};
    if !valid(input, rows, out, BRIDGE_WINDOW + BRIDGE_BATCH) || legacy_unread < -1 {
        return -1;
    }
    let count = (legacy_unread >= 0).then_some(legacy_unread.min(BRIDGE_WINDOW as i64) as usize);
    // SAFETY: bounded lengths with separate buffers supplied by caller.
    unsafe {
        bridge(
            std::slice::from_raw_parts(input.cast::<[i64; 4]>(), rows),
            retained,
            count,
            std::slice::from_raw_parts_mut(out, rows + BRIDGE_HEADER),
        )
        .map_or(-1, |n| n as i32)
    }
}

/// Check the target, grants, deadline and outcome of a reviewed invite.
///
/// # Safety
/// Caller provides nine initialized, aligned i64 values readable for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_invite_review_v1(input: *const i64, words: usize) -> u8 {
    if words != 9 || input.is_null() || !input.is_aligned() {
        return 0;
    }
    // SAFETY: checked length and alignment and caller guarantees valid words.
    let values = unsafe { &*input.cast::<[i64; 9]>() };
    conest_core::telegram::invite_review(values)
}

/// Effective group invitation capacity. Unknown inputs cannot grant rights.
#[unsafe(no_mangle)]
pub extern "C" fn conest_telegram_invite_limit_v1(
    supergroup: u8,
    role: u8,
    defaults: u8,
    individual: u8,
) -> u8 {
    if supergroup > 1 || defaults > 1 || individual > 1 {
        return 0;
    }
    conest_core::telegram::invite_limit(supergroup == 1, role, defaults == 1, individual == 1)
}

/// Validate search authority and select member rows. Passing zero rows
/// checks just the requesting user's role and permits null buffers.
///
/// # Safety
/// Caller provides a separate readable array of (user ID, role) pairs
/// and an exclusive initialized u32 output array, both of length rows.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_members_v1(
    actor: i64,
    viewer: u8,
    channel: u8,
    input: *const i64,
    rows: usize,
    out: *mut u32,
) -> i32 {
    use conest_core::telegram::{MAX_MEMBERS, members};
    if channel > 1 {
        return -1;
    }
    if rows == 0 {
        return members(actor, viewer, channel == 1, &[], &mut []).map_or(-1, |_| 0);
    }
    if !valid(input, rows, out, MAX_MEMBERS) {
        return -1;
    }
    // SAFETY: checked counts and alignment, caller-guaranteed ranges.
    unsafe {
        members(
            actor,
            viewer,
            channel == 1,
            std::slice::from_raw_parts(input.cast::<[i64; 2]>(), rows),
            std::slice::from_raw_parts_mut(out, rows),
        )
        .map_or(-1, |count| count as i32)
    }
}

/// Return one hit bit per record, or -1 for an invalid search block.
///
/// # Safety
/// Caller provides an aligned array of units initialized UTF-16 values,
/// beginning with the query followed by the length-delimited records.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_search_v1(
    input: *const u16,
    units: usize,
    query: usize,
    count: usize,
    filter: u8,
) -> i64 {
    use conest_core::telegram::{MAX_SEARCH_UNITS, search};
    if input.is_null() || !input.is_aligned() || units > MAX_SEARCH_UNITS {
        return -1;
    }
    // SAFETY: bounded length in the caller's initialized range.
    let block = unsafe { std::slice::from_raw_parts(input, units) };
    search(block, query, count, filter).map_or(-1, i64::from)
}

/// Bounded per-login notification index. Operation 0 observes a group
/// batch and returns a one-based added index (zero means no offer) plus
/// bit 16 when the prior notification must be retired. Operations 1 and
/// 2 withdraw or check a chat/message pair.
///
/// # Safety
/// Caller provides exclusive access to 1536 aligned i64 words, initially
/// zero. The first 1024 words are reserved for state. Added IDs, then
/// removed IDs, occupy the tail for this synchronous call only.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_notices_v1(
    state: *mut i64,
    words: usize,
    operation: u8,
    key: i64,
    value: i64,
    added: usize,
    removed: usize,
) -> i32 {
    use conest_core::telegram::{NOTICE_LIMIT, NoticeReplay};
    if state.is_null()
        || !state.is_aligned()
        || words != 6 * NOTICE_LIMIT
        || added > NOTICE_LIMIT
        || removed > NOTICE_LIMIT
    {
        return -1;
    }
    // SAFETY: bounded, disjoint slices within the caller's initialized range.
    let (pairs, input) = unsafe {
        (
            std::slice::from_raw_parts_mut(state.cast::<[i64; 2]>(), NOTICE_LIMIT * 2),
            std::slice::from_raw_parts(state.add(4 * NOTICE_LIMIT), added + removed),
        )
    };
    let Some(mut replay) = NoticeReplay::from_state(pairs) else {
        return -1;
    };
    match operation {
        0 => {
            let (new, retired) = input.split_at(added);
            replay
                .observe(key, value, new, retired)
                .map_or(-1, |decision| {
                    (i32::from(decision.remove_prior) << 16)
                        | decision.offer.map_or(0, |i| i as i32 + 1)
                })
        }
        1 => {
            replay.withdraw(key, value);
            0
        }
        2 => i32::from(replay.allowed(key, value)),
        _ => -1,
    }
}

/// Pack seconds in the high 32 bits and displayed width and height in
/// the remaining 16 bits each. Zero means unsupported or invalid.
///
/// # Safety
/// Caller provides an initialized contiguous MP4 moov payload of length
/// `length` bytes for the duration of this synchronous call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_video_v1(input: *const u8, length: usize) -> i64 {
    use conest_core::telegram::{MAX_MOVIE_BYTES, video};
    if input.is_null() || !(1..=MAX_MOVIE_BYTES).contains(&length) {
        return 0;
    }
    // SAFETY: checked byte count and caller-provided extent.
    let bytes = unsafe { std::slice::from_raw_parts(input, length) };
    video(bytes).map_or(0, |[seconds, width, height]| {
        (i64::from(seconds) << 32) | (i64::from(width) << 16) | i64::from(height)
    })
}

/// Return the selected TDLib photo row or -1 if none is eligible.
///
/// # Safety
/// Caller provides a readable, aligned range of rows tuples containing
/// file ID, byte count, width and height in that order.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_photo_v1(input: *const i64, rows: usize) -> i32 {
    use conest_core::telegram::{MAX_PHOTO_SIZES, photo};
    if !(1..=MAX_PHOTO_SIZES).contains(&rows) || input.is_null() || !input.is_aligned() {
        return -1;
    }
    // SAFETY: bounded count and caller-provided aligned four-field tuples.
    let sizes = unsafe { std::slice::from_raw_parts(input.cast::<[i64; 4]>(), rows) };
    photo(sizes).map_or(-1, |i| i as i32)
}

/// Evaluate a literal filter. Input starts with length folded UTF-16 units,
/// followed by length original units in transform mode (capacity nonzero).
/// -1 is invalid, -2 blocked, -3 unchanged. Nonnegative values are the
/// exact output length; insufficient capacity leaves the output untouched.
///
/// # Safety
/// Caller holds readable aligned input and program areas of the lengths
/// described above, and a disjoint writable output of capacity UTF-16
/// units, which may be null only in filter-only mode.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_rules_v1(
    input: *const u16,
    length: usize,
    program: *const u16,
    units: usize,
    out: *mut u16,
    capacity: usize,
) -> i32 {
    use conest_core::telegram::{MAX_RULE_UNITS, RuleResult, rules};
    if length > MAX_RULE_UNITS
        || units > MAX_RULE_UNITS
        || capacity > MAX_RULE_UNITS
        || input.is_null()
        || !input.is_aligned()
        || program.is_null()
        || !program.is_aligned()
        || (capacity > 0 && (out.is_null() || !out.is_aligned()))
    {
        return -1;
    }
    // SAFETY: count limits checked above; caller supplies all ranges.
    let plan = unsafe {
        let folded = std::slice::from_raw_parts(input, length);
        let source = (capacity > 0).then(|| std::slice::from_raw_parts(input.add(length), length));
        rules(folded, source, std::slice::from_raw_parts(program, units))
    };
    match plan {
        None => -1,
        Some(RuleResult::Blocked) => -2,
        Some(RuleResult::Unchanged) => -3,
        Some(RuleResult::Replaced(text)) => {
            if text.len() <= capacity && !text.is_empty() {
                // SAFETY: distinct buffer with checked capacity.
                unsafe { std::ptr::copy_nonoverlapping(text.as_ptr(), out, text.len()) };
            }
            text.len() as i32
        }
    }
}

/// Check the extension of a local path before invoking a desktop viewer.
///
/// # Safety
/// Caller provides a readable extension of len bytes for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_view_suffix_v1(extension: *const u8, len: usize) -> u8 {
    if extension.is_null() || !(2..=4).contains(&len) {
        return 0;
    }
    // SAFETY: bounded length and caller-provided readable bytes.
    let suffix = unsafe { std::slice::from_raw_parts(extension, len) };
    u8::from(conest_core::telegram::view_suffix(suffix))
}

/// Check volume space for a Telegram document and outstanding transfers.
///
/// # Safety
/// Caller provides an aligned array of rows initialized triples of i64
/// (file, size, bytes on disk), or null when rows is zero.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_download_budget_v1(
    file: i64,
    bytes: i64,
    free: i64,
    total: i64,
    reserve: u8,
    input: *const i64,
    rows: usize,
) -> u8 {
    use conest_core::telegram::{MAX_TRANSFERS, download_budget};
    if reserve > 1 || rows >= MAX_TRANSFERS {
        return 0;
    }
    let active = if rows == 0 {
        &[]
    } else {
        if input.is_null() || !input.is_aligned() {
            return 0;
        }
        // SAFETY: count and alignment checked, initialized rows guaranteed by caller.
        unsafe { std::slice::from_raw_parts(input.cast::<[i64; 3]>(), rows) }
    };
    u8::from(download_budget(
        file,
        bytes,
        free,
        total,
        reserve != 0,
        active,
    ))
}

/// Approve a bounded viewing copy. The extension is ASCII without a dot.
///
/// # Safety
/// Caller provides a readable extension of len bytes for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_document_v1(
    extension: *const u8,
    len: usize,
    bytes: i64,
    occupied: i64,
    count: i64,
    free: i64,
) -> u8 {
    if extension.is_null() || !(2..=4).contains(&len) {
        return 0;
    }
    // SAFETY: bounded length and caller-provided readable bytes.
    let suffix = unsafe { std::slice::from_raw_parts(extension, len) };
    u8::from(conest_core::telegram::document(
        suffix, bytes, occupied, count, free,
    ))
}

/// Validate comment thread IDs. Bit 53 marks a repeated anchor, as for chat history.
///
/// # Safety
/// Caller provides rows initialized triples of i64, aligned for this call.
/// Input may be null for an empty page.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_discussion_v1(
    chat: i64,
    root: i64,
    before: i64,
    triples: *const i64,
    rows: usize,
) -> i64 {
    if rows > 50 {
        return -1;
    }
    let input = if rows == 0 {
        &[]
    } else {
        if triples.is_null() || !triples.is_aligned() {
            return -1;
        }
        // SAFETY: count bounded above and the caller provides full triples.
        unsafe { std::slice::from_raw_parts(triples.cast::<[i64; 3]>(), rows) }
    };
    conest_core::telegram::discussion(chat, root, before, input)
        .map_or(-1, |(skip, next)| next | (i64::from(skip) << 53))
}

/// Identify a local audio file from at most four KiB of header data.
///
/// # Safety
/// Caller provides a readable header of len bytes for this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn conest_telegram_audio_v1(
    header: *const u8,
    len: usize,
    total_bytes: i64,
) -> u8 {
    if header.is_null() || !(12..=4096).contains(&len) {
        return 0;
    }
    // SAFETY: bounded length and caller-provided readable bytes.
    let bytes = unsafe { std::slice::from_raw_parts(header, len) };
    conest_core::telegram::audio(bytes, total_bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn message_updates_reject_foreign_and_malformed_replies() {
        let plan = conest_telegram_message_update_v1;
        assert_eq!(plan(0, 2, 3, 4, 0, 0, 0), 0);
        assert_eq!(plan(1, 2, 2, 4, 5, 1, 3), 15);
        assert_eq!(plan(1, 2, 2, 4, 5, 255, 0), 0);
        assert_eq!(plan(1, 2, 2, 4, 5, 1, 255), 0);
        assert_eq!(plan(2, 2, 2, 4, 5, 3, 1), 3);
    }

    #[test]
    fn deletions_accept_preview_only_and_reject_invalid_buffers() {
        let mut ids = [9, -11, 12, 11, 9];
        let mut actions = [0; 3];
        let input = ids.as_mut_ptr();
        let out = actions.as_mut_ptr();
        // SAFETY: each range is valid or rejected before access.
        unsafe {
            assert_eq!(conest_telegram_deletions_v1(input, 3, 2, -11, 1, out), 3);
            assert_eq!(actions, [2, 1, 0]);
            assert_eq!(conest_telegram_deletions_v1(input, 0, 1, 9, 1, out), 2);
            assert_eq!(conest_telegram_deletions_v1(input, 0, 0, 9, 1, out), -1);
            assert_eq!(
                conest_telegram_deletions_v1(input, 3, usize::MAX, 9, 1, out),
                -1
            );
            assert_eq!(
                conest_telegram_deletions_v1(input, usize::MAX, 2, 9, 1, out),
                -1
            );
            assert_eq!(conest_telegram_deletions_v1(input, 3, 2, 9, 2, out), -1);
            assert_eq!(
                conest_telegram_deletions_v1(input, 3, 2, 9, 0, std::ptr::null_mut()),
                -1
            );
            assert_eq!(
                conest_telegram_deletions_v1(std::ptr::null_mut(), 3, 2, 9, 0, out),
                -1
            );
        }
    }

    #[test]
    fn schedule_action_requires_two_complete_rows_and_context() {
        let row = [-4, 7, 42, 52, 0, 0, 100, 135];
        let mut input = [0; 21];
        input[..8].copy_from_slice(&row);
        input[8..16].copy_from_slice(&row);
        input[16..].copy_from_slice(&[42, 80, 3, 0, 123]);
        let check = conest_telegram_schedule_action_v1;
        let words = input.as_ptr();
        // SAFETY: initialized input or rejected before dereferencing.
        unsafe {
            assert_eq!(check(words, 21), 3);
            assert_eq!(check(words, 20), 0);
            assert_eq!(check(words, 22), 0);
            assert_eq!(check(std::ptr::null(), 21), 0);
            assert_eq!(check(words.byte_add(1), 21), 0);
        }
    }

    #[test]
    fn reviewed_group_validates_full_identifiers_and_evidence() {
        let group = (1_i64 << 36) + 71;
        let review = conest_telegram_reviewed_group_v1;
        assert_eq!(review(group, group, 1, 1, 1, 3), 1);
        assert_eq!(review(group, 71, 1, 1, 1, 3), 0);
        assert_eq!(review(group, group, 2, 2, 3, 60), 0);
        assert_eq!(review(group, group, 2, 2, 3, 124), 1);
        assert_eq!(review(group, group, 3, 3, 3, 188), 0);
        assert_eq!(review(group, group, 3, 3, 3, 444), 1);
        assert_eq!(review(group, group, 3, 3, 3, u16::MAX), 0);
    }

    #[test]
    fn video_note_grant_does_not_change_legacy_mask() {
        assert_eq!(conest_telegram_posting_v1(1, 4, 0, 1, 0), 255);
        assert_eq!(conest_telegram_posting_v2(1, 4, 0, 1, 0), 1023);
        assert_eq!(conest_telegram_posting_v2(511, 2, 257, 0, 0), 257);
        assert_eq!(conest_telegram_posting_v2(511, 2, 21, 0, 0), 21);
        assert_eq!(conest_telegram_posting_v2(511, 3, 0, 1, 2), 0);
        assert_eq!(conest_telegram_posting_v2(511, 4, 0, 2, 1), 0);
    }

    #[test]
    fn spoiler_creation_uses_only_the_supplied_section_buffer() {
        let text = [65, 10, 66];
        let mut sections = [1, 1, 0];
        // SAFETY: valid arrays or length rejected before dereference.
        unsafe {
            assert_eq!(
                conest_telegram_spoiler_create_v1(text.as_ptr(), 3, sections.as_mut_ptr(), 3),
                1
            );
            assert_eq!(sections, [2, 1, 0]);
            assert_eq!(
                conest_telegram_spoiler_create_v1(text.as_ptr(), 3, std::ptr::null_mut(), 3),
                -1
            );
            assert_eq!(
                conest_telegram_spoiler_create_v1(text.as_ptr(), 3, sections.as_mut_ptr(), 2),
                -1
            );
        }
    }

    #[test]
    fn spoiler_normalization_checks_lengths_and_merges_in_place() {
        let text = [65u16, 66, 67, 68];
        let mut ranges = [2u32, 2, 1, 1];
        // SAFETY: both arrays are valid or the size is rejected before use.
        unsafe {
            assert_eq!(
                conest_telegram_spoilers_v1(text.as_ptr(), 4, ranges.as_mut_ptr(), 2),
                1
            );
            assert_eq!(&ranges[..2], &[1, 3]);
            assert_eq!(
                conest_telegram_spoilers_v1(text.as_ptr(), 4, ranges.as_mut_ptr(), 257),
                -1
            );
            assert_eq!(
                conest_telegram_spoilers_v1(text.as_ptr(), 20_001, ranges.as_mut_ptr(), 1),
                -1
            );
        }
    }

    #[test]
    fn file_index_has_one_owner_and_checks_each_replacement() {
        let handle = conest_telegram_files_new_v1();
        let data = [1i64, 3, 7];
        let none = std::ptr::null();
        let mut out = [0i64; 2];
        // SAFETY: exclusively owned during this test and released once.
        unsafe {
            assert_eq!(
                conest_telegram_files_replace_v1(handle, 8, 0, 0, 0, data.as_ptr(), 3),
                1
            );
            assert_eq!(
                conest_telegram_files_replace_v1(handle, 9, 2, 0, 7, none, 0),
                1
            );
            assert_eq!(
                conest_telegram_files_lookup_v1(handle, 7, 0, out.as_mut_ptr(), 2),
                2
            );
            assert_eq!(out, [8, 9]);
            assert_eq!(
                conest_telegram_files_replace_v1(handle, 8, 3, 7, 5, none, 0),
                1
            );
            assert_eq!(
                conest_telegram_files_lookup_v1(handle, 7, 0, out.as_mut_ptr(), 2),
                1
            );
            assert_eq!(out[0], 9);
            assert_eq!(
                conest_telegram_files_lookup_v1(handle, 0, 1, out.as_mut_ptr(), 2),
                2
            );
            assert_eq!(
                conest_telegram_files_replace_v1(handle, 8, 0, 0, 0, none, 401),
                0
            );
            assert_eq!(
                conest_telegram_files_replace_v1(handle, 8, 0, 0, 0, none, 1),
                0
            );
            assert_eq!(
                conest_telegram_files_lookup_v1(handle, 7, 0, out.as_mut_ptr(), 1),
                -1
            );
            conest_telegram_files_free_v1(handle);
        }
    }

    #[test]
    fn context_requires_checked_triples_and_exact_center() {
        let rows = [-5, 11, 1, -5, 10, 0, -5, 9, 0];
        // SAFETY: valid triples or arguments rejected before dereference.
        unsafe {
            assert_eq!(
                conest_telegram_context_v1(-5, 10, rows.as_ptr(), 3),
                (1i64 << 32) | 6
            );
            assert_eq!(conest_telegram_context_v1(-5, 10, rows.as_ptr(), 32), -1);
            assert_eq!(conest_telegram_context_v1(-5, 10, std::ptr::null(), 3), -1);
        }
    }

    #[test]
    fn unread_context_targets_the_incoming_row_not_the_read_marker() {
        let rows = [-5, 15, 2, -5, 13, 0, -5, 11, 8, -5, 10, 0];
        // SAFETY: valid triples or arguments rejected before dereference.
        unsafe {
            assert_eq!(
                conest_telegram_unread_context_v1(-5, 10, rows.as_ptr(), 4),
                (1i64 << 32) | 14
            );
            assert_eq!(
                conest_telegram_unread_context_v1(-5, 10, rows.as_ptr(), 3),
                -1
            );
            assert_eq!(
                conest_telegram_unread_context_v1(-5, 10, rows.as_ptr(), 32),
                -1
            );
            assert_eq!(
                conest_telegram_unread_context_v1(-5, 10, std::ptr::null(), 3),
                -1
            );
        }
    }

    #[test]
    fn history_media_only_accepts_a_complete_pair_of_matching_slots() {
        let mut rows = [[-5, 10, 3, 1790000000, 0, 1, 7, 100]; 2];
        // SAFETY: valid arrays or length rejected before dereference.
        unsafe {
            assert_eq!(
                conest_telegram_history_media_v1(rows.as_flattened().as_ptr(), 16),
                1
            );
            rows[1][6] = 2;
            assert_eq!(
                conest_telegram_history_media_v1(rows.as_flattened().as_ptr(), 16),
                0
            );
            assert_eq!(
                conest_telegram_history_media_v1(rows.as_flattened().as_ptr(), 8),
                0
            );
            assert_eq!(conest_telegram_history_media_v1(std::ptr::null(), 16), 0);
        }
    }

    #[test]
    fn invite_review_rejects_partial_or_missing_fields() {
        let values = [-7, 3, 0, -7, 3, 0, 0, 1, -7];
        // SAFETY: valid arrays or length rejected before dereference.
        unsafe {
            assert_eq!(conest_telegram_invite_review_v1(values.as_ptr(), 9), 2);
            assert_eq!(conest_telegram_invite_review_v1(values.as_ptr(), 8), 0);
            assert_eq!(conest_telegram_invite_review_v1(std::ptr::null(), 9), 0);
        }
    }

    #[test]
    fn photo_album_needs_known_mode_and_at_least_two_rows() {
        let input = [[300, 20, 20, 0, 0, 0]; 2];
        let ptr = input.as_flattened().as_ptr();
        // SAFETY: two complete rows or rejected before dereference.
        unsafe {
            assert_eq!(conest_telegram_photo_album_v1(ptr, 2, 0), 2);
            assert_eq!(conest_telegram_photo_album_v1(ptr, 2, 2), 0);
            assert_eq!(conest_telegram_photo_album_v1(ptr, 1, 0), 0);
            assert_eq!(conest_telegram_photo_album_v1(std::ptr::null(), 2, 0), 0);
        }
    }

    #[test]
    fn calendar_lookup_never_wraps_a_provider_timestamp() {
        assert_eq!(conest_telegram_date_context_v1(11, 86411, 45, 33), 45);
        assert_eq!(conest_telegram_date_context_v1(11, 86411, 45, 10), 0);
        assert_eq!(conest_telegram_date_context_v1(11, 86411, 45, i64::MAX), -1);
    }

    #[test]
    fn failed_row_reads_exactly_two_rows_and_a_reply_chat() {
        let row = [9, 4, 3, 10, 0, 7, 42, 100, 3];
        let mut input = [0; 19];
        input[..9].copy_from_slice(&row);
        input[9..18].copy_from_slice(&row);
        let check = conest_telegram_failed_row_v1;
        let words = input.as_ptr();
        // SAFETY: initialized input or rejected before dereferencing.
        unsafe {
            assert_eq!(check(words, 19), 1);
            assert_eq!(check(words, 18), 0);
            assert_eq!(check(words, 21), 0);
            assert_eq!(check(std::ptr::null(), 19), 0);
            assert_eq!(check(words.cast::<u8>().add(1).cast(), 19), 0);
        }
    }

    #[test]
    fn retry_requires_both_rows_and_all_conditions() {
        let row = [9, 4, 3, 10, 0, 7, 42, 100, 3];
        let mut input = [0; 21];
        input[..9].copy_from_slice(&row);
        input[9..18].copy_from_slice(&row);
        input[20] = 1;
        let check = conest_telegram_retry_v1;
        let words = input.as_ptr();
        // SAFETY: initialized input or rejected before dereferencing.
        unsafe {
            assert_eq!(check(words, 21), 1);
            assert_eq!(check(words, 22), 0);
            assert_eq!(check(words, 20), 0);
            assert_eq!(check(std::ptr::null(), 21), 0);
            assert_eq!(check(words.cast::<u8>().add(1).cast(), 21), 0);
        }
    }

    #[test]
    fn positions_require_bounded_independent_arrays_and_exact_mode() {
        let input = [0, 5, 1, -1, 6, 0];
        let rows = input.as_ptr();
        let mut actions = [0; 2];
        let out = actions.as_mut_ptr();
        let plan = conest_telegram_positions_v1;
        // SAFETY: complete arrays or rejected before dereferencing.
        unsafe {
            assert_eq!(plan(rows, 1, 1, 1, out), 2);
            assert_eq!(actions, [0, 1]);
            assert_eq!(plan(rows, 1, 1, 0, out), 1);
            assert_eq!(actions[0], 1);
            assert_eq!(plan(rows, 1, 1, 2, out), -1);
            assert_eq!(plan(rows, 0, 0, 1, out), -1);
            assert_eq!(plan(rows, usize::MAX, 1, 1, out), -1);
            assert_eq!(plan(rows, 1, 67, 1, out), -1);
            assert_eq!(plan(std::ptr::null(), 1, 1, 1, out), -1);
            assert_eq!(plan(rows, 1, 1, 1, std::ptr::null_mut()), -1);
            assert_eq!(plan(rows.cast::<u8>().add(1).cast(), 1, 1, 1, out), -1);
        }
    }

    #[test]
    fn draft_resume_requires_the_full_pair_and_both_grants() {
        let row = [1, 2, 1, 2, 1, 2, 1, 2, 10, 3];
        // SAFETY: initialized aligned row or rejected before dereference.
        unsafe {
            assert_eq!(conest_telegram_draft_resume_v1(row.as_ptr(), 10), 1);
            assert_eq!(conest_telegram_draft_resume_v1(row.as_ptr(), 9), 0);
            assert_eq!(conest_telegram_draft_resume_v1(std::ptr::null(), 10), 0);
            assert_eq!(
                conest_telegram_draft_resume_v1(row.as_ptr().cast::<u8>().add(1).cast(), 10),
                0
            );
        }
    }

    #[test]
    fn dialog_filters_reject_bad_arrays_and_unknown_modes() {
        let rows = [1, 2 | 8, 4, 1 | 128];
        let mut output = [0u16; 4];
        let input = rows.as_ptr();
        let out = output.as_mut_ptr();
        // SAFETY: nonempty disjoint arrays or rejected before dereferencing.
        unsafe {
            assert_eq!(conest_telegram_dialog_filter_v1(input, 4, 1, out), 1);
            assert_eq!(conest_telegram_dialog_filter_v1(input, 4, 5, out), 1);
            assert_eq!(conest_telegram_dialog_filter_v1(input, 4, 8, out), -1);
            assert_eq!(conest_telegram_dialog_filter_v1(input, 3001, 1, out), -1);
            assert_eq!(
                conest_telegram_dialog_filter_v1(std::ptr::null(), 4, 1, out),
                -1
            );
            assert_eq!(
                conest_telegram_dialog_filter_v1(input, 4, 1, std::ptr::null_mut()),
                -1
            );
        }
        assert_eq!(output[0], 3);
    }

    #[test]
    fn history_documents_need_a_full_v3_request() {
        let rows = [[-5, 10, 3, 1790000000, 0, 26, 7, 100]; 2];
        let input = rows.as_flattened().as_ptr();
        // SAFETY: valid arrays or length rejected before dereference.
        unsafe {
            assert_eq!(conest_telegram_history_media_v2(input, 16), 0);
            assert_eq!(conest_telegram_history_media_v3(input, 16), 1);
            assert_eq!(conest_telegram_history_media_v3(input, 17), 0);
            assert_eq!(conest_telegram_history_media_v3(std::ptr::null(), 16), 0);
        }
    }

    #[test]
    fn history_audio_needs_a_full_v2_request() {
        let rows = [[-5, 10, 3, 1790000000, 0, 8, 7, 100]; 2];
        let input = rows.as_flattened().as_ptr();
        // SAFETY: valid arrays or length rejected before dereference.
        unsafe {
            assert_eq!(conest_telegram_history_media_v1(input, 16), 0);
            assert_eq!(conest_telegram_history_media_v2(input, 16), 1);
            assert_eq!(conest_telegram_history_media_v2(input, 15), 0);
            assert_eq!(conest_telegram_history_media_v2(std::ptr::null(), 16), 0);
        }
    }

    #[test]
    fn recovery_rejects_unknown_events_and_observes_cooldown() {
        assert_eq!(conest_telegram_recovery_v1(5, 4, 30_000), 6);
        assert_eq!(conest_telegram_recovery_v1(3, 5, 29_999), 4);
        assert_eq!(conest_telegram_recovery_v1(5, 255, u32::MAX), 0);
    }

    #[test]
    fn poll_creation_requires_a_whole_bounded_payload() {
        let fields = [1, 81, 1, 65, 1, 66];
        // SAFETY: valid array or arguments rejected before dereference.
        unsafe {
            assert_eq!(conest_telegram_poll_create_v1(fields.as_ptr(), 6, 2), 1);
            assert_eq!(conest_telegram_poll_create_v1(fields.as_ptr(), 6, 1), 0);
            assert_eq!(conest_telegram_poll_create_v1(fields.as_ptr(), 5, 2), 0);
            assert_eq!(conest_telegram_poll_create_v1(fields.as_ptr(), 2522, 2), 0);
            assert_eq!(conest_telegram_poll_create_v1(std::ptr::null(), 6, 2), 0);
        }
    }

    #[test]
    fn polls_check_lengths_before_reading_option_indexes() {
        let order = [1u8, 0, 0, 0];
        // SAFETY: valid pair array or arguments rejected before dereference.
        unsafe {
            assert_eq!(conest_telegram_poll_v1(order.as_ptr(), 2, 127, 0, 7), 1);
            assert_eq!(conest_telegram_poll_v1(order.as_ptr(), 65, 127, 0, 7), -1);
            assert_eq!(conest_telegram_poll_v1(std::ptr::null(), 2, 0, 0, 7), -1);
        }
    }

    #[test]
    fn audio_sniffing_checks_buffer_bounds() {
        let mut data = [0u8; 42];
        data[..10].copy_from_slice(&[102, 76, 97, 67, 128, 0, 0, 34, 0, 16]);
        data[19] = 1;
        // SAFETY: valid local header and invalid lengths rejected before dereferencing.
        unsafe {
            assert_eq!(conest_telegram_audio_v1(data.as_ptr(), 42, 100), 3);
            assert_eq!(conest_telegram_audio_v1(data.as_ptr(), 4097, 8200), 0);
            assert_eq!(conest_telegram_audio_v1(std::ptr::null(), 42, 100), 0);
        }
    }

    #[test]
    fn discussion_rows_use_triples_and_bound_repeated_anchors() {
        let data = [-20, 15, 5, -20, 13, 5];
        // SAFETY: two complete triples and deliberately rejected invalid lengths.
        unsafe {
            assert_eq!(
                conest_telegram_discussion_v1(-20, 5, 15, data.as_ptr(), 2),
                (1 << 53) | 13
            );
            assert_eq!(
                conest_telegram_discussion_v1(-20, 5, 15, data.as_ptr(), 51),
                -1
            );
            assert_eq!(
                conest_telegram_discussion_v1(-20, 5, 15, std::ptr::null(), 1),
                -1
            );
        }
    }

    #[test]
    fn downloads_read_only_bounded_numeric_transfer_rows() {
        let data = [1i64, 200, 150, 2, 50, 0];
        let check = |input, rows, reserve, free| {
            // SAFETY: initialized triples or invalid inputs rejected before access.
            unsafe {
                conest_telegram_download_budget_v1(3, 20, free, 1024 << 20, reserve, input, rows)
            }
        };
        let room = (128 << 20) + 120;
        assert_eq!(check(data.as_ptr(), 2, 1, room), 1);
        assert_eq!(check(data.as_ptr(), 2, 1, room - 1), 0);
        assert_eq!(check(std::ptr::null(), 0, 0, room), 1);
        assert_eq!(check(std::ptr::null(), 1, 0, room), 0);
        assert_eq!(check(data.as_ptr().wrapping_byte_add(1), 2, 1, room), 0);
        assert_eq!(check(data.as_ptr(), 2, 2, room), 0);
        assert_eq!(check(data.as_ptr(), 2000, 1, room), 0);
        assert_eq!(check(data.as_ptr(), usize::MAX, 1, room), 0);
    }

    #[test]
    fn document_extensions_are_bounded_before_reading() {
        // SAFETY: out-of-range lengths and nulls reject without dereference.
        unsafe {
            let input = b"opus".as_ptr();
            assert_eq!(conest_telegram_view_suffix_v1(input, 4), 1);
            assert_eq!(conest_telegram_view_suffix_v1(input, 5), 0);
            assert_eq!(conest_telegram_view_suffix_v1(std::ptr::null(), 3), 0);
            assert_eq!(conest_telegram_document_v1(input, 4, 1, 0, 0, i64::MAX), 1);
            assert_eq!(conest_telegram_document_v1(input, 5, 1, 0, 0, i64::MAX), 0);
            assert_eq!(
                conest_telegram_document_v1(std::ptr::null(), 3, 1, 0, 0, i64::MAX),
                0
            );
        }
    }

    #[test]
    fn cursor_distinguishes_empty_filtered_pages_and_repeated_history() {
        let ids = [42, 40];
        // SAFETY: initialized ID pair or rejected null and oversize inputs.
        unsafe {
            assert_eq!(
                conest_telegram_cursor_v1(42, -1, ids.as_ptr(), 2),
                (1 << 53) | 40
            );
            assert_eq!(conest_telegram_cursor_v1(42, 0, ids.as_ptr(), 2), 0);
            assert_eq!(conest_telegram_cursor_v1(42, 30, std::ptr::null(), 0), 30);
            assert_eq!(conest_telegram_cursor_v1(42, -1, std::ptr::null(), 1), -1);
            assert_eq!(conest_telegram_cursor_v1(42, -1, std::ptr::null(), 101), -1);
            assert_eq!(conest_telegram_cursor_v1(42, -2, ids.as_ptr(), 2), -1);
        }
    }

    #[test]
    fn notice_index_uses_one_bounded_buffer() {
        let mut words = [0i64; 1536];
        words[1024..1027].copy_from_slice(&[4, 6, 5]);
        let ptr = words.as_mut_ptr();
        // SAFETY: the initialized array has exactly the contract length.
        unsafe {
            assert_eq!(
                conest_telegram_notices_v1(ptr, 1536, 0, 9, 5, 2, 1),
                (1 << 16) | 2
            );
            assert_eq!(conest_telegram_notices_v1(ptr, 1536, 0, 9, 5, 2, 0), 0);
            assert_eq!(conest_telegram_notices_v1(ptr, 1536, 1, 7, 9, 0, 0), 0);
            assert_eq!(conest_telegram_notices_v1(ptr, 1536, 2, 7, 9, 0, 0), 0);
            assert_eq!(conest_telegram_notices_v1(ptr, 1536, 2, 7, 10, 0, 0), 1);
            assert_eq!(conest_telegram_notices_v1(ptr, 1536, 0, 9, 5, 257, 0), -1);
            assert_eq!(conest_telegram_notices_v1(ptr, 1, 0, 9, 5, 0, 0), -1);
        }
    }

    #[test]
    fn report_exact_filtered_length_before_writing() {
        let input = [97u16, 97, 65, 65];
        let rules = [0u16, 1, 97, 2, 66, 66, 2, 98, 98];
        let mut output = [0u16; 4];
        // SAFETY: disjoint arrays. Two folded and two original units.
        unsafe {
            assert_eq!(
                conest_telegram_rules_v1(
                    input.as_ptr(),
                    2,
                    rules.as_ptr(),
                    rules.len(),
                    output.as_mut_ptr(),
                    3
                ),
                4
            );
            assert_eq!(output, [0; 4]);
            assert_eq!(
                conest_telegram_rules_v1(
                    input.as_ptr(),
                    2,
                    rules.as_ptr(),
                    rules.len(),
                    output.as_mut_ptr(),
                    4
                ),
                4
            );
            assert_eq!(output, [66; 4]);
            assert_eq!(
                conest_telegram_rules_v1(
                    input.as_ptr(),
                    2,
                    rules.as_ptr(),
                    rules.len() - 1,
                    output.as_mut_ptr(),
                    4
                ),
                -1
            );
            assert_eq!(
                conest_telegram_rules_v1(
                    input.as_ptr(),
                    2,
                    rules.as_ptr(),
                    rules.len(),
                    std::ptr::null_mut(),
                    1
                ),
                -1
            );
        }
    }

    #[test]
    fn bridge_batch_api_rejects_bad_shapes_before_reading() {
        let lengths = [20_u32; 50];
        let input = lengths.as_ptr();
        // SAFETY: only valid lengths and aligned buffers can reach a read.
        unsafe {
            assert_eq!(conest_telegram_bridge_batches_v1(input, 3, 3, 66), 6);
            assert_eq!(
                conest_telegram_bridge_batches_v1(input, 50, 1, 50),
                (1_i64 << 50) - 1
            );
            assert_eq!(conest_telegram_bridge_batches_v1(input, 0, 20, 32), -1);
            assert_eq!(conest_telegram_bridge_batches_v1(input, 51, 20, 32), -1);
            assert_eq!(
                conest_telegram_bridge_batches_v1(std::ptr::null(), 3, 3, 32),
                -1
            );
            assert_eq!(
                conest_telegram_bridge_batches_v1(input.byte_add(1), 3, 3, 32),
                -1
            );
        }
    }

    #[test]
    fn live_history_packs_partial_and_rejects_bad_shapes() {
        let ids = [8, 10, 8, 10, 9, 5];
        let mut out = [0; 6];
        // SAFETY: disjoint arrays. Null pointers and invalid counts reject
        // before any dereference, except for the accepted empty page.
        unsafe {
            let input = ids.as_ptr();
            let output = out.as_mut_ptr();
            assert_eq!(
                conest_telegram_history_page_v1(input, 6, 2, 4, 0, output),
                (1 << 17) | 4
            );
            assert_eq!(out[..4], [5, 0, 4, 1]);
            assert_eq!(
                conest_telegram_history_page_v1(input, 3, 2, 2, 0, output),
                0
            );
            assert_eq!(
                conest_telegram_history_page_v1(input, 3, 2, 2, 1, output),
                2
            );
            assert_eq!(out[..2], [2, 1]);
            assert_eq!(
                conest_telegram_history_page_v1(input, 6, 2, 3, 0, output),
                -1
            );
            assert_eq!(
                conest_telegram_history_page_v1(input, 6, 2, 4, 2, output),
                -1
            );
            assert_eq!(
                conest_telegram_history_page_v1(std::ptr::null(), 6, 2, 4, 0, output),
                -1
            );
            assert_eq!(
                conest_telegram_history_page_v1(input, 6, 2, 4, 0, std::ptr::null_mut()),
                -1
            );
            assert_eq!(
                conest_telegram_history_page_v1(input, 501, 400, 100, 0, output),
                -1
            );
            assert_eq!(
                conest_telegram_history_page_v1(std::ptr::null(), 0, 0, 1, 0, std::ptr::null_mut()),
                0
            );
        }
    }

    #[test]
    fn reject_invalid_arrays_and_report_continuation() {
        let ids = (1..=401).collect::<Vec<i64>>();
        let mut ix = [0u32; 401];
        // SAFETY: disjoint arrays. Invalid sizes and nulls reject without dereference.
        unsafe {
            assert_eq!(
                conest_telegram_directory_v1(1, 0, ids.as_ptr(), 26, ix.as_mut_ptr()),
                (1 << 16) | 24
            );
            assert_eq!((ix[0], ix[23]), (1, 24));
            assert_eq!(
                conest_telegram_directory_v1(1, 0, ids.as_ptr(), 257, ix.as_mut_ptr()),
                -1
            );
            assert_eq!(
                conest_telegram_history_v1(ids.as_ptr(), 401, ix.as_mut_ptr()),
                (1 << 16) | 400
            );
            assert_eq!((ix[0], ix[399]), (1, 400));
            assert_eq!(
                conest_telegram_history_v1(std::ptr::null(), 1, ix.as_mut_ptr()),
                -1
            );
        }
    }
}
