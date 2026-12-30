//! Selection and literal filter policies for one TDLib login. Inputs are
//! borrowed per call. The file lookup holds numeric hints for one login.
use std::collections::{BTreeMap, BTreeSet};

pub const MAX_CONTACTS: usize = 256;
pub const CONTACT_PAGE: usize = 24;
pub const HISTORY_WINDOW: usize = 400;
pub const MAX_ROWS: usize = HISTORY_WINDOW + 100;
const MAX_USER: i64 = (1 << 53) - 1;

#[derive(Debug, PartialEq, Eq)]
pub struct Selection {
    pub count: usize,
    /// Another contact page exists or older messages left the live window.
    pub more: bool,
}

/// Preserve TDLib relevance and count unique selectable peers, including
/// across page boundaries. Saved Messages has its own action.
pub fn directory(actor: i64, offset: usize, ids: &[i64], indices: &mut [u32]) -> Option<Selection> {
    if !(1..=MAX_USER).contains(&actor)
        || offset > ids.len()
        || ids.len() > MAX_CONTACTS
        || indices.len() < ids.len()
    {
        return None;
    }
    let mut seen = BTreeSet::new();
    let mut count = 0;
    for (index, &id) in ids.iter().enumerate() {
        if id == actor || !(1..=MAX_USER).contains(&id) || !seen.insert(id) || seen.len() <= offset
        {
            continue;
        }
        if count == CONTACT_PAGE {
            return Some(Selection { count, more: true });
        }
        indices[count] = index as u32;
        count += 1;
    }
    Some(Selection { count, more: false })
}

/// The input is the live cache followed by the accepted TDLib page. Later
/// versions win by identity. Retain the newest distinct messages in ascending
/// order. A replacement alone must never invalidate a completed history.
pub fn history(ids: &[i64], indices: &mut [u32]) -> Option<Selection> {
    if ids.len() > MAX_ROWS || indices.len() < ids.len() {
        return None;
    }
    let order = &mut indices[..ids.len()];
    for (i, slot) in order.iter_mut().enumerate() {
        *slot = i as u32;
    }
    Some(select_history(ids, order))
}

fn select_history(ids: &[i64], order: &mut [u32]) -> Selection {
    order.sort_unstable_by_key(|&i| (ids[i as usize], i));
    let mut unique = 0;
    for i in 0..order.len() {
        let index = order[i];
        if i + 1 == order.len() || ids[index as usize] != ids[order[i + 1] as usize] {
            order[unique] = index;
            unique += 1;
        }
    }
    let skip = unique.saturating_sub(HISTORY_WINDOW);
    order.copy_within(skip..unique, 0);
    Selection {
        count: unique - skip,
        more: skip != 0,
    }
}

#[derive(Debug, PartialEq, Eq)]
pub struct HistoryPage {
    /// Indices into the cache followed by the raw reply. Zero rows means
    /// the request proved exhaustion. A rejected request returns None.
    pub window: Selection,
    /// Salvaged rows are displayable but cannot establish a read boundary.
    pub valid: bool,
}

/// Validate the live chat's next page and select its complete new window.
/// The cache is ascending. The TDLib reply is descending, with zero retaining
/// the slot of any row the adapter could not decode for this chat.
pub fn history_page(
    ids: &[i64],
    cached: usize,
    requested: usize,
    refresh: bool,
    indices: &mut [u32],
) -> Option<HistoryPage> {
    if cached > HISTORY_WINDOW
        || !(1..=100).contains(&requested)
        || ids.len() > cached + requested
        || indices.len() < ids.len()
    {
        return None;
    }
    let (cache, page) = ids.split_at_checked(cached)?;
    if !cache.windows(2).all(|pair| pair[0] < pair[1]) {
        return None;
    }
    let before = if refresh {
        0
    } else {
        cache.first().copied().unwrap_or(0)
    };
    if page.is_empty() || (before > 0 && page == [before]) {
        // A single-slot request leaves no room after an inclusive anchor.
        // An empty refresh cannot prove that the *older* side is exhausted.
        return (!refresh && (page.is_empty() || requested > 1)).then_some(HistoryPage {
            window: Selection {
                count: 0,
                more: false,
            },
            valid: true,
        });
    }

    // The usual older page is disjoint after skipping an optional anchor.
    // Assemble the ascending window directly, without sorting the cache.
    if let Some((skip, _)) = cursor(before, None, page) {
        let accepted = page.len() - usize::from(skip);
        let keep = accepted.min(HISTORY_WINDOW - cached);
        for (i, slot) in indices[..keep].iter_mut().enumerate() {
            *slot = (cached + usize::from(skip) + keep - 1 - i) as u32;
        }
        for (i, slot) in indices[keep..keep + cached].iter_mut().enumerate() {
            *slot = i as u32;
        }
        return Some(HistoryPage {
            window: Selection {
                count: cached + keep,
                more: keep < accepted,
            },
            valid: true,
        });
    }

    // Refreshes can replace old revisions. An overlapping older reply can
    // fill a gap, but must never overwrite a newer copy already in the chat.
    let mut valid = before == 0;
    let mut previous = MAX_USER + 1;
    let mut count = cached;
    for (i, &id) in page.iter().enumerate() {
        if !(1..=MAX_USER).contains(&id) {
            valid = false;
            continue;
        }
        if before > 0 && id >= before && cache.binary_search(&id).is_ok() {
            continue;
        }
        valid &= id < previous;
        previous = id;
        indices[count] = (cached + i) as u32;
        count += 1;
    }
    if count == cached {
        return None;
    }
    for (i, slot) in indices[..cached].iter_mut().enumerate() {
        *slot = i as u32;
    }
    Some(HistoryPage {
        window: select_history(ids, &mut indices[..count]),
        valid,
    })
}

/// History may return a copy of the preceding anchor. A filtered search
/// instead supplies the inclusive start of the next page. Neither is allowed
/// to repeat a delivered row or move the cursor towards newer messages.
pub fn cursor(before: i64, continuation: Option<i64>, ids: &[i64]) -> Option<(bool, i64)> {
    if ids.len() > 100
        || !(0..=MAX_USER).contains(&before)
        || (before == 0 && continuation.is_none())
    {
        return None;
    }
    let mut previous = MAX_USER + 1;
    for &id in ids {
        if id <= 0 || id >= previous || (before != 0 && id > before) {
            return None;
        }
        previous = id;
    }
    if let Some(next) = continuation {
        if next < 0 || next >= previous || (before > 0 && next >= before) {
            return None;
        }
        return Some((false, next));
    }
    let skip = ids.first() == Some(&before);
    Some((
        skip,
        if ids.len() == usize::from(skip) {
            0
        } else {
            previous
        },
    ))
}

/// Validate an exact target with up to 15 newer neighbors. Each row is
/// chat, message, and hidden/expiring/non-final flags. No adjacent message
/// may stand in for a missing or hidden anchor. The mask indexes raw slots.
pub fn context(chat: i64, anchor: i64, rows: &[[i64; 3]]) -> Option<(u32, usize)> {
    context_window(chat, anchor, rows, false)
}

/// Focus the first incoming row after the confirmed, visible inbox marker.
/// In this mode bit 3 indicates an outgoing row. Never skip a concealed
/// first incoming message and present a later message as the boundary.
pub fn unread_context(chat: i64, marker: i64, rows: &[[i64; 3]]) -> Option<(u32, usize)> {
    context_window(chat, marker, rows, true)
}

/// Return the last searchable second of an explicit local calendar day.
/// The adjacent midnights account for daylight saving transitions. A
/// lookup earlier than the requested day is empty, never a substitute.
/// A zero message timestamp prepares a lookup before receiving a row.
pub fn date_context(start: i64, next: i64, now: i64, message_time: i64) -> i64 {
    let last = i64::from(i32::MAX);
    if !(1..=last).contains(&start)
        || !(start + 20 * 3600..=start + 28 * 3600).contains(&next)
        || !(start..=last).contains(&now)
        || message_time < 0
    {
        return -1;
    }
    let through = now.min(next - 1);
    match message_time {
        t if t > through => -1,
        t if t > 0 && t < start => 0,
        _ => through,
    }
}

fn context_window(
    chat: i64,
    anchor: i64,
    rows: &[[i64; 3]],
    first_unread: bool,
) -> Option<(u32, usize)> {
    if chat == 0
        || !(-MAX_USER..=MAX_USER).contains(&chat)
        || !(1..=MAX_USER).contains(&anchor)
        || !(1..=31).contains(&rows.len())
    {
        return None;
    }
    let mut previous = MAX_USER + 1;
    let mut found = None;
    let mut visible = 0u32;
    let allowed = if first_unread { 15 } else { 7 };
    for (i, &[peer, id, flags]) in rows.iter().enumerate() {
        if peer != chat || id <= 0 || id >= previous || !(0..=allowed).contains(&flags) {
            return None;
        }
        previous = id;
        if flags & 7 == 0 {
            visible |= 1 << i;
            if id == anchor && i <= 15 {
                found = Some(i);
            }
        }
    }
    let boundary = found?;
    let focus = if first_unread {
        rows[..boundary].iter().rposition(|row| row[2] & 8 == 0)?
    } else {
        boundary
    };
    (visible & (1 << focus) != 0).then_some((visible, focus))
}

/// A read-only recovery turn. States 1..=3 are a pending request, pending
/// during an outage and pending after restoration. States 4..=5 are a
/// transient failure before or during an outage. State 6 consumes one
/// recovery and the caller returns to idle. There is no timer or replay.
pub fn recovery(state: u8, event: u8, elapsed_ms: u32) -> u8 {
    if state > 5 {
        return 0;
    }
    match (state, event) {
        (_, 1) => 1,     // new request
        (_, 2) => 2,     // new request while offline
        (1 | 3, 3) => 2, // network unavailable
        (4, 3) => 5,
        (2, 4) => 3, // network restored before the pending answer
        (5, 4) | (3, 5) => {
            if elapsed_ms >= 30_000 {
                6
            } else {
                4
            }
        }
        (2, 5) => 5, // transient failure while offline
        (1, 5) => 4,
        (_, 3..=5) => state,
        _ => 0,
    }
}

/// Build the entity ranges for an explicit spoiler composer. Sections
/// alternate between optional public and required hidden text. A single
/// newline separates each nonempty pair. Replace the consumed lengths
/// in place with offset/length pairs in TDLib's UTF-16 units.
pub fn spoiler_create(text: &[u16], sections: &mut [u32]) -> Option<usize> {
    if !(1..=4096).contains(&text.len())
        || !(3..=17).contains(&sections.len())
        || sections.len().is_multiple_of(2)
    {
        return None;
    }
    let mut at = 0;
    for i in 0..sections.len() {
        let n = sections[i] as usize;
        if n == 0 {
            if i % 2 == 1 {
                return None;
            }
            continue;
        }
        if at != 0 {
            if text.get(at) != Some(&10) {
                return None;
            }
            at += 1;
        }
        let end = at.checked_add(n)?;
        let part = text.get(at..end)?;
        let mut visible = false;
        for result in char::decode_utf16(part.iter().copied()) {
            let c = result.ok()?;
            if c.is_control() && c != '\n'
                || matches!(c, '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
            {
                return None;
            }
            visible |= !c.is_whitespace();
        }
        if !visible {
            return None;
        }
        if i % 2 == 1 {
            sections[i - 1] = at as u32;
        }
        at = end;
    }
    (at == text.len()).then_some(sections.len() / 2)
}

pub const MAX_CHATS: usize = 3000;
pub const FILE_CHATS: usize = MAX_CHATS + 8;

/// TDLib offsets and lengths count UTF-16 code units. Validate every span
/// before merging overlaps and touching runs. The caller conceals the
/// whole message if any span is malformed, never a partial result.
pub fn spoilers(text: &[u16], ranges: &mut [[u32; 2]]) -> Option<usize> {
    if !(1..=20_000).contains(&text.len()) || !(1..=256).contains(&ranges.len()) {
        return None;
    }
    let boundary = |at: usize| {
        at == 0
            || at == text.len()
            || !((0xd800..=0xdbff).contains(&text[at - 1]) && (0xdc00..=0xdfff).contains(&text[at]))
    };
    for &[start, length] in ranges.iter() {
        let end = start.checked_add(length)? as usize;
        if length == 0 || end > text.len() || !boundary(start as usize) || !boundary(end) {
            return None;
        }
    }
    ranges.sort_unstable();
    let mut count = 0;
    for i in 0..ranges.len() {
        let [start, length] = ranges[i];
        if count > 0 {
            let previous: &mut [u32; 2] = &mut ranges[count - 1];
            if start <= previous[0] + previous[1] {
                previous[1] = previous[1].max(start + length - previous[0]);
                continue;
            }
        }
        ranges[count] = [start, length];
        count += 1;
    }
    Some(count)
}

/// File IDs in TDLib are 32-bit. A compact sorted window per chat retains
/// duplicate references, including rows which have not yet joined a chat.
/// Dart rechecks the full ID in every selected window, so a malformed legacy
/// ID sharing low bits costs an extra candidate, never an incorrect update.
#[derive(Default)]
pub struct FileWindows(BTreeMap<i64, Vec<u32>>);

impl FileWindows {
    pub fn replace(&mut self, chat: i64, files: &[i64]) -> bool {
        if files.is_empty() {
            self.0.remove(&chat);
            return true;
        }
        if files.len() > HISTORY_WINDOW
            || (self.0.len() >= FILE_CHATS && !self.0.contains_key(&chat))
        {
            return false;
        }
        let mut ids = Vec::with_capacity(files.len().next_power_of_two());
        ids.extend(files.iter().map(|&id| id as u32));
        ids.sort_unstable();
        self.0.insert(chat, ids);
        true
    }

    pub fn change(&mut self, chat: i64, old: Option<i64>, new: Option<i64>) -> bool {
        if let Some(old) = old {
            let Some(ids) = self.0.get_mut(&chat) else {
                return false;
            };
            let Ok(at) = ids.binary_search(&(old as u32)) else {
                return false;
            };
            ids.remove(at);
            if ids.is_empty() && new.is_none() {
                self.0.remove(&chat);
            }
        }
        if let Some(new) = new {
            if self.0.len() >= FILE_CHATS && !self.0.contains_key(&chat) {
                return false;
            }
            let ids = self.0.entry(chat).or_default();
            // The live insertion precedes eviction of one oldest row.
            if ids.len() > HISTORY_WINDOW {
                return false;
            }
            let id = new as u32;
            let at = ids.partition_point(|&v| v < id);
            ids.insert(at, id);
        }
        true
    }

    /// None selects every file-bearing chat for login retirement. Reject a
    /// short output before writing a partial list that could miss a transfer.
    pub fn lookup(&self, file: Option<i64>, out: &mut [i64]) -> Option<usize> {
        if out.len() < self.0.len() {
            return None;
        }
        let mut count = 0;
        for (&chat, ids) in &self.0 {
            if file.is_none_or(|id| ids.binary_search(&(id as u32)).is_ok()) {
                out[count] = chat;
                count += 1;
            }
        }
        Some(count)
    }
}

#[derive(Debug, PartialEq, Eq)]
pub struct DialogOrder {
    pub count: usize,
    /// Existing clients maintain a deployed order for equal positions.
    pub ties: bool,
}

/// Order all list rows, or only writable non-origin private chats and
/// groups. Saved Messages is handled independently of its list position.
pub fn dialogs(keys: &[i64], targets: Option<&[u8]>, indices: &mut [u32]) -> Option<DialogOrder> {
    if keys.len() > MAX_CHATS
        || keys.len() > indices.len()
        || targets.is_some_and(|flags| flags.len() != keys.len())
    {
        return None;
    }
    let mut count = 0;
    for (i, &order) in keys.iter().enumerate() {
        if let Some(flags) = targets {
            const WRITABLE: u8 = 8;
            const ORIGIN: u8 = 16;
            let f = flags[i];
            let kind = f & 7;
            if order <= 0
                || !matches!(kind, 1 | 2)
                || f & WRITABLE == 0
                || f & ORIGIN != 0
                || f & !31 != 0
            {
                continue;
            }
        }
        indices[count] = i as u32;
        count += 1;
    }
    let order = &mut indices[..count];
    order.sort_unstable_by_key(|&i| (std::cmp::Reverse(keys[i as usize]), i));
    let ties = order
        .windows(2)
        .any(|p| keys[p[0] as usize] == keys[p[1] as usize]);
    Some(DialogOrder { count, ties })
}

/// Identify the exact failed outgoing TDLib message before a retry or
/// removal. Each row carries chat, message, sender, date, edit, reply,
/// file, size and flags. The final word is the explicit reply chat.
/// Text, file names and paths never enter this policy.
pub fn failed_row(input: &[i64; 19]) -> bool {
    let &[chat, id, sender, date, edit, reply, file, size, flags, ..] = input;
    let fresh_size = input[16];
    let reply_chat = input[18];
    // Bits 0-2 are outgoing, failed, scheduled. The remaining flags bind
    // visibility, expiration, caption placement and the sender's type.
    input[..7] == input[9..16]
        && flags == input[17]
        && flags & !511 == 0
        && flags & 7 == 3
        && chat != 0
        && (-MAX_USER..=MAX_USER).contains(&chat)
        && (1..=MAX_USER).contains(&id)
        && sender != 0
        && (-MAX_USER..=MAX_USER).contains(&sender)
        && (sender > 0 || flags & 256 != 0)
        && (0..=i32::MAX as i64).contains(&date)
        && (0..=i32::MAX as i64).contains(&edit)
        && (0..=MAX_USER).contains(&reply)
        && (reply_chat == 0 || (reply_chat == chat && reply > 0))
        && (0..=i32::MAX as i64).contains(&file)
        && size >= 0
        && fresh_size >= 0
        && (file != 0 || fresh_size == 0)
        && (size == 0 || size == fresh_size)
}

/// Retrying also requires zero Stars and only can_retry set. Changing
/// the sender, replacing a quote, dropping a reply and waiting all require
/// a different decision. These terms never grant permission to delete.
pub fn retry(input: &[i64; 21]) -> bool {
    input[19] == 0 && input[20] == 1 && input.first_chunk::<19>().is_some_and(failed_row)
}

/// Main, archive and the 64 folders supported by this client.
pub const MAX_POSITIONS: usize = 66;

/// Reconcile a complete list snapshot (new chat, last message, draft) or a
/// single position change. Rows contain list (-1 archive, 0 main, >0 folder),
/// TDLib order and pin. Output selects stale prior rows to remove, followed
/// by changed incoming rows to publish, in their original order.
pub fn positions(
    prior: &[[i64; 3]],
    next: &[[i64; 3]],
    replace: bool,
    out: &mut [u8],
) -> Option<usize> {
    fn index(rows: &[[i64; 3]]) -> Option<[u8; MAX_POSITIONS]> {
        let mut keys = [0; MAX_POSITIONS];
        let active = keys.get_mut(..rows.len())?;
        for (i, &[list, _, pin]) in rows.iter().enumerate() {
            if !(-1..=i64::from(i32::MAX)).contains(&list) || !matches!(pin, 0 | 1) {
                return None;
            }
            active[i] = i as u8;
        }
        let key = |&i: &u8| rows[i as usize][0];
        active.sort_unstable_by_key(key);
        if active.windows(2).any(|p| key(&p[0]) == key(&p[1])) {
            return None;
        }
        Some(keys)
    }

    fn find(rows: &[[i64; 3]], keys: &[u8], list: i64) -> Option<[i64; 3]> {
        let i = keys[..rows.len()]
            .binary_search_by_key(&list, |&i| rows[i as usize][0])
            .ok()?;
        Some(rows[keys[i] as usize])
    }

    if (!replace && next.len() != 1) || out.len() < prior.len() + next.len() {
        return None;
    }
    let before = index(prior)?;
    let after = index(next)?;
    let mut count = 0;
    for (i, &[list, _, _]) in prior.iter().enumerate() {
        let remove = find(next, &after, list).map_or(replace, |row| row[1] == 0);
        if remove {
            out[count] = i as u8;
            count += 1;
        }
    }
    for (i, &row) in next.iter().enumerate() {
        if row[1] == 0 {
            continue;
        }
        let old = find(prior, &before, row[0]);
        if !replace && prior.len() == MAX_POSITIONS && old.is_none() {
            return None;
        }
        if old != Some(row) {
            out[count] = (prior.len() + i) as u8;
            count += 1;
        }
    }
    Some(count)
}

/// Retain and restore only a plain composer that has never been submitted.
/// Each endpoint is actor, chat, destination kind and destination identity.
/// The host attests to the same selected database and uninterrupted login;
/// no text, authentication material or database identifier crosses the ABI.
pub fn draft_resume(input: &[i64; 10]) -> bool {
    let &[
        actor,
        chat,
        kind,
        peer,
        next_actor,
        next_chat,
        next_kind,
        next_peer,
        units,
        flags,
    ] = input;
    // A positive continuity proof and posting grant are necessary. Reply
    // anchors and every pending, failed or ambiguous send invalidate the row.
    const SCOPE: i64 = 1;
    const WRITABLE: i64 = 2;
    if flags != SCOPE | WRITABLE
        || !(1..=20_000).contains(&units)
        || !(1..=MAX_USER).contains(&actor)
        || chat == 0
        || !(-MAX_USER..=MAX_USER).contains(&chat)
        || !(1..=MAX_USER).contains(&peer)
        || (actor, chat, kind, peer) != (next_actor, next_chat, next_kind, next_peer)
    {
        return false;
    }
    match kind {
        1 => peer != actor, // private
        2 => peer == actor, // Saved Messages
        3..=5 => true,      // basic group, supergroup or channel
        _ => false,
    }
}

/// Select from one already ordered inbox, archive or folder. Each byte
/// encodes a chat kind and the presence of unread messages, a manual
/// reminder, mentions, reactions and a local draft. No content is needed.
pub fn dialog_filter(rows: &[u8], filter: u8, out: &mut [u16]) -> Option<usize> {
    if rows.len() > MAX_CHATS || out.len() < rows.len() || filter > 7 {
        return None;
    }
    const INBOX: u8 = 8;
    const REMINDER: u8 = 16;
    const MENTIONS: u8 = 32;
    const REACTIONS: u8 = 64;
    const DRAFT: u8 = 128;
    let mut count = 0;
    for (index, &flags) in rows.iter().enumerate() {
        let kind = flags & 7;
        if kind > 5 {
            return None;
        }
        let keep = match filter {
            0 => true,
            1 => flags & (INBOX | REMINDER | MENTIONS | REACTIONS) != 0,
            // Direct conversations include Saved Messages and secret chats.
            2 => matches!(kind, 1 | 4 | 5),
            3 => kind == 2,
            4 => kind == 3,
            5 => flags & DRAFT != 0,
            6 => flags & MENTIONS != 0,
            7 => flags & REACTIONS != 0,
            _ => return None,
        };
        if keep {
            out[count] = index as u16;
            count += 1;
        }
    }
    Some(count)
}

/// The caller interns each distinct standard emoji once. Owned reactions
/// remain removable. Otherwise TDLib must allow the reaction, with no
/// contradictory Premium requirement in another section. Preserve the first
/// occurrence in the selected, top, recent and popular lists.
pub fn reactions(rows: &[[u16; 2]], can_add: bool, out: &mut [u16]) -> Option<usize> {
    const MAX: usize = 288;
    if rows.len() > MAX || out.len() < rows.len() {
        return None;
    }
    let mut states = [0u8; MAX];
    for &[id, state] in rows {
        if usize::from(id) >= rows.len() || state > 2 {
            return None;
        }
        states[usize::from(id)] |= 1 << state;
    }
    let mut count = 0;
    for &[id, _] in rows {
        let flags = std::mem::take(&mut states[usize::from(id)]);
        if flags & 1 != 0 || can_add && flags == 2 {
            out[count] = id;
            count += 1;
        }
    }
    Some(count)
}

/// A send may complete before TDLib replies. Only a response for the
/// intended chat and outgoing local message can retire a draft.
#[repr(i32)]
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Delivery {
    Invalid = 0,
    Failed = 1,
    Pending = 2,
    Sent = 3,
}

/// A single reviewed photo album. Each row is byte length, dimensions,
/// outgoing local ID, media album ID and delivery disposition. Before
/// dispatch the last three fields must be zero. After dispatch, partial
/// results require manual reconciliation in the chat.
pub fn photo_album(rows: &[[i64; 6]], response: bool) -> Delivery {
    use Delivery::*;
    if !(2..=10).contains(&rows.len()) {
        return Invalid;
    }
    let mut result = Sent;
    for (i, &[bytes, width, height, id, album, state]) in rows.iter().enumerate() {
        if !(1..=10 * 1024 * 1024).contains(&bytes)
            || !(1..=10_000).contains(&width)
            || !(1..=10_000).contains(&height)
        {
            return Invalid;
        }
        if !response {
            if id != 0 || album != 0 || state != 0 {
                return Invalid;
            }
            continue;
        }
        if !(1..=MAX_USER).contains(&id)
            || album == 0
            || album != rows[0][4]
            || rows[..i].iter().any(|row| row[3] == id)
        {
            return Invalid;
        }
        match state {
            2 => result = Pending,
            3 => {}
            _ => return Invalid,
        }
    }
    if response { result } else { Pending }
}

pub fn delivery(
    destination: i64,
    chat: i64,
    local_id: i64,
    outgoing_message: bool,
    state: u8,
    early: u8,
) -> Delivery {
    use Delivery::*;
    if destination == 0 || chat != destination || local_id <= 0 || !outgoing_message {
        return Invalid;
    }
    // State: 0 sent, 1 pending, 2 failed. Early update keyed by local
    // message ID: 0 none, 1 succeeded, 2 failed. A failure wins conflicts.
    match (state, early) {
        (0..=2, 2) | (2, 0..=1) => Failed,
        (1, 0) => Pending,
        (0, 0..=1) | (1, 1) => Sent,
        _ => Invalid,
    }
}

/// Reconcile a preview (0), send confirmation (1) or send failure (2).
/// State is incoming, sent, pending or failed. The adapter reports which
/// local copies are pending (cache 1, preview 2), an existing sent row (4),
/// a conflicting final ID (8), and scheduled delivery (16).
/// Output bits accept the event, retire the cached temporary row, retire
/// its preview, and publish the final row. Early replies can settle the
/// composer without requiring a matching row to have arrived first.
pub fn message_update(
    kind: u8,
    destination: i64,
    chat: i64,
    id: i64,
    local_id: i64,
    state: u8,
    context: u8,
) -> u8 {
    if chat != destination
        || chat == 0
        || !(-MAX_USER..=MAX_USER).contains(&chat)
        || !(1..=MAX_USER).contains(&id)
        || state > 3
        || context > 31
    {
        return 0;
    }
    if kind == 0 {
        return u8::from(local_id == 0 && context == 0);
    }
    if !(1..=MAX_USER).contains(&local_id)
        || !matches!((kind, state), (1, 1) | (2, 1 | 3))
        || (kind == 1 && context & 8 != 0)
    {
        return 0;
    }
    if context & 16 != 0 {
        return 1;
    }
    // A repeat may retire a local pending copy, but it cannot overwrite
    // edits already applied to the confirmed message or relay it again.
    let publish = kind == 1 && context & 4 == 0;
    1 | ((context & 3) << 1) | (u8::from(publish) << 3)
}

pub const DELETION_BATCH: usize = 512;

/// One portion of a permanent TDLib deletion. Negative row IDs are outgoing.
/// Mark rows for retention (0), removal (1), or text-free notice (2). The
/// preview may follow the new tail (3) only when it was in the live window.
pub fn deletions(
    rows: &[i64],
    removed: &mut [i64],
    preview: i64,
    notices: bool,
    actions: &mut [u8],
) -> Option<u8> {
    if rows.len() > HISTORY_WINDOW
        || !(1..=DELETION_BATCH).contains(&removed.len())
        || actions.len() < rows.len()
    {
        return None;
    }
    removed.sort_unstable();
    let action = |row: i64| {
        if row == 0
            || !(-MAX_USER..=MAX_USER).contains(&row)
            || removed.binary_search(&row.abs()).is_err()
        {
            0
        } else if notices && row > 0 {
            2
        } else {
            1
        }
    };
    let mut last = action(preview);
    for (&row, slot) in rows.iter().zip(actions) {
        *slot = action(row);
        if *slot != 0 && row.unsigned_abs() == preview.unsigned_abs() {
            last = 3;
        }
    }
    Some(last)
}

/// Evaluate Telegram content movement at the time of use. Input flags
/// encode chat protection, message protection, self-destruction, secret or
/// unsupported chat, unsent, scheduled, deleted and built-in media viewer.
/// Return bits: local copy, native forward, external open, in-app fetch,
/// and linked-device copy. Forwarding still needs fresh server permission.
pub fn content_access(flags: u8) -> u8 {
    if flags & (4 | 32 | 64) != 0 {
        return 0;
    }
    let internal = flags & 128 != 0;
    if flags & (1 | 2 | 8) != 0 {
        return if internal { 8 } else { 0 };
    }
    if flags & 16 != 0 {
        1 | 4 | 8
    } else {
        1 | 2 | 4 | 8 | 16
    }
}

/// Choose one evictable chat without sorting or allocating another list.
/// Rows are chat id, main order, flags (1 unsent draft, 2 active request).
/// The first row wins exact ties. A draft cannot be reloaded from TDLib.
pub fn eviction(rows: &[[i64; 3]]) -> Option<usize> {
    if rows.len() > MAX_CHATS {
        return None;
    }
    let mut victim = None;
    for (index, &[_id, order, flags]) in rows.iter().enumerate() {
        if !(0..=3).contains(&flags) {
            return None;
        }
        let key = (flags & 1, flags & 2, order, index);
        if victim.is_none_or(|old| key < old) {
            victim = Some(key);
        }
    }
    victim.map(|(_, _, _, i)| i)
}

pub const MAX_SCHEDULED: usize = 256;

fn editable_schedule(flags: i64, at: i64, now: i64) -> bool {
    flags == 7 && at > now
}

/// One TDLib scheduled-message snapshot. Rows are message id, date (zero
/// for online delivery), and flags for this sender, text, fixed date,
/// recurrence, grouped sends, paid/managed content and local send state.
/// Output is chronological, with bit 16 allowing an explicit time change.
pub fn schedule(rows: &[[i64; 3]], now: i64, out: &mut [u32]) -> Option<usize> {
    if rows.len() > MAX_SCHEDULED || out.len() < rows.len() || !(1..=i32::MAX as i64).contains(&now)
    {
        return None;
    }
    let mut ids = BTreeSet::new();
    let order = &mut out[..rows.len()];
    for (i, &[id, at, flags]) in rows.iter().enumerate() {
        if !(1..=MAX_USER).contains(&id)
            || !ids.insert(id)
            || !(0..=i32::MAX as i64).contains(&at)
            || !(0..=127).contains(&flags)
            || (flags & 4 != 0 && at == 0)
        {
            return None;
        }
        let editable = editable_schedule(flags, at, now);
        order[i] = i as u32 | (u32::from(editable) << 16);
    }
    order.sort_unstable_by_key(|&slot| {
        let [id, at, _] = rows[(slot & 0xffff) as usize];
        (at == 0, at, id)
    });
    Some(order.len())
}

/// Decide the next step for one reviewed change. A schedule is independent
/// of the live timeline. Only an exact, freshly reloaded row can be changed.
/// Rows contain chat, message, sender, creation, edit, reply, scheduled time
/// and schedule flags. Bit 7 means the complete plain text was reviewable.
/// The tail contains the account, current time, action, new time and evidence.
/// Returns 0 to reject, 1 to request permissions, 2 to reload or 3 to apply.
pub fn schedule_action(input: &[i64; 21]) -> u8 {
    const OUTSIDE_HISTORY: i64 = 1;
    const PROPERTIES: i64 = 2;
    const EDIT: i64 = 4;
    const DELETE_SELF: i64 = 8;
    const NO_REVOKE: i64 = 16;
    const RELOADED: i64 = 32;
    const SAME_TEXT: i64 = 64;

    let &[chat, id, sender, created, edited, reply, at, flags, ..] = input;
    let &[.., actor, now, action, target, evidence] = input;
    let valid_flags = |value: i64| {
        (0..=255).contains(&value)
            && editable_schedule(value & 127, at, now)
            && (action == 1 || (value & 128 != 0 && reply == 0))
    };
    if chat == 0
        || !(-MAX_USER..=MAX_USER).contains(&chat)
        || !(1..=MAX_USER).contains(&id)
        || !(1..=MAX_USER).contains(&actor)
        || sender != actor
        || !(0..=i32::MAX as i64).contains(&created)
        || !(0..=i32::MAX as i64).contains(&edited)
        || !(0..=MAX_USER).contains(&reply)
        || !(1..=i32::MAX as i64).contains(&now)
        || at > i32::MAX as i64
        || !valid_flags(flags)
        || !(0..=127).contains(&evidence)
    {
        return 0;
    }

    let required = match action {
        1 if target > now
            && target <= i32::MAX as i64
            && target <= now + 365 * 86400
            && target != at =>
        {
            EDIT
        }
        2 if target == 0 => EDIT,
        3 if target == 0 && evidence & OUTSIDE_HISTORY != 0 => DELETE_SELF | NO_REVOKE,
        _ => return 0,
    };
    if evidence & PROPERTIES == 0 {
        return u8::from(evidence & !OUTSIDE_HISTORY == 0);
    }
    if evidence & required != required {
        return 0;
    }
    if evidence & RELOADED == 0 {
        return if evidence & SAME_TEXT == 0 { 2 } else { 0 };
    }
    if input[..7] == input[8..15] && valid_flags(input[15]) && evidence & SAME_TEXT != 0 {
        return 3;
    }
    0
}

/// Validate a freshly fetched group before a reviewed post or discussion
/// reply. Kinds are basic group, supergroup and channel. Each evidence bit
/// requires an explicit TDLib value, never a guess about a missing field.
/// The current chat permissions are applied separately by posting_v2.
pub fn reviewed_group(
    expected: i64,
    found: i64,
    kind: u8,
    actual: u8,
    role: u8,
    evidence: u16,
) -> bool {
    const ACTIVE: u16 = 1;
    const NOT_UPGRADED: u16 = 2;
    const NOT_FORUM: u16 = 4;
    const NOT_BROADCAST_GROUP: u16 = 8;
    const NOT_DIRECT_GROUP: u16 = 16;
    const FREE: u16 = 32;
    const VISIBLE_ADMIN: u16 = 64;
    const UNSIGNED: u16 = 128;
    const HIDDEN_SENDER: u16 = 256;
    const ORDINARY: u16 = NOT_FORUM | NOT_BROADCAST_GROUP | NOT_DIRECT_GROUP | FREE;
    if expected <= 0
        || expected != found
        || kind != actual
        || !(1..=4).contains(&role)
        || evidence > 0x1ff
    {
        return false;
    }
    let required = match kind {
        1 => ACTIVE | NOT_UPGRADED,
        // A group administrator or creator must post under their own identity.
        2 if role >= 3 => ORDINARY | VISIBLE_ADMIN,
        2 => ORDINARY,
        // Channel posts must not expose the reviewed account or a signature.
        3 => ORDINARY | UNSIGNED | HIDDEN_SENDER,
        _ => return false,
    };
    evidence & required == required
}

/// Fold chat defaults, the current actor's role and personal restrictions.
/// Low bits are basic, photo, video, document, voice, audio, sticker. Bit 7
/// permits reactions independently of posting. Role 5 is the non-admin
/// default before a group role lookup and for direct chats.
pub fn posting(defaults: u8, role: u8, personal: u8, channel: bool, publisher: bool) -> u8 {
    posting_v2(defaults.into(), role, personal.into(), channel, publisher) as u8
}

/// Bit 8 permits video notes independently of regular videos and voice notes.
/// Bit 9 permits posting a poll, separate from answering one.
/// Reject unknown bits before considering publisher overrides.
pub fn posting_v2(defaults: u16, role: u8, personal: u16, channel: bool, publisher: bool) -> u16 {
    const ALL: u16 = 0x3ff;
    if (defaults | personal) > ALL {
        return 0;
    }
    let candidate = match role {
        1 | 5 => defaults,
        2 => defaults & personal,
        3 | 4 => ALL,
        _ => return 0,
    };
    if channel && !(role == 4 || (role == 3 && publisher)) {
        return candidate & defaults & 128;
    }
    if candidate & 1 == 0 {
        candidate & 128
    } else {
        candidate
    }
}

/// UTF-16 question and at most ten answers, each prefixed by its unit
/// length. Count Unicode scalars, never split emoji, and validate the
/// complete post-filter payload against the current TDLib answer limit.
pub const MAX_POLL_INPUT: usize = 1 + 2 * 255 + 10 * (1 + 2 * 100);

pub fn poll_create(mut words: &[u16], limit: usize) -> bool {
    if words.len() > MAX_POLL_INPUT || limit < 2 {
        return false;
    }
    let mut fields: [&[u16]; 11] = [&[]; 11];
    let mut count = 0;
    while let Some((&size, rest)) = words.split_first() {
        if count > limit || count == fields.len() {
            return false;
        }
        let Some((field, tail)) = rest.split_at_checked(usize::from(size)) else {
            return false;
        };
        let maximum = if count == 0 { 255 } else { 100 };
        if field.is_empty()
            || field.len() > maximum * 2
            || count > 1 && fields[1..count].contains(&field)
        {
            return false;
        }
        let mut content = false;
        for (i, result) in char::decode_utf16(field.iter().copied()).enumerate() {
            let Ok(c) = result else {
                return false;
            };
            if i >= maximum || c.is_control() || matches!(c, '\u{2028}' | '\u{2029}') {
                return false;
            }
            content |= !c.is_whitespace();
        }
        if !content {
            return false;
        }
        fields[count] = field;
        count += 1;
        words = tail;
    }
    count >= 3
}

/// Validate TDLib's complete display permutation before mapping a vote to
/// a wire index. Each row is the original zero-based option number followed
/// by chosen, pending and media bits. Only the first answer to an unrestricted,
/// anonymous single-choice text poll is offered. Bit 7 is results visibility.
pub fn poll(options: &[[u8; 2]], flags: u8, close: i64, now: i64) -> Option<u8> {
    if !(2..=64).contains(&options.len()) || !(0..=i32::MAX as i64).contains(&close) || now <= 0 {
        return None;
    }
    let mut seen = 0u64;
    let mut vote = flags & 127 == 127 && (close == 0 || close > now);
    for &[index, state] in options {
        if usize::from(index) >= options.len() || state > 7 || seen & (1u64 << index) != 0 {
            return None;
        }
        seen |= 1u64 << index;
        vote &= state == 0;
    }
    Some(u8::from(vote) | ((flags >> 7) << 1))
}

/// A direct chat's TDLib outbox watermark and eligible bubble indicator.
/// Flags encode matching direct peer, outgoing, sent, scheduled,
/// self-destructing and deleted, respectively. Unknown flags suppress UI.
pub fn outbox(prior: i64, marker: i64, message: i64, flags: u8) -> (i64, u8) {
    let old = if (0..=MAX_USER).contains(&prior) {
        prior
    } else {
        0
    };
    let next = if (old..=MAX_USER).contains(&marker) {
        marker
    } else {
        old
    };
    let status = if flags != 0b111 || !(1..=MAX_USER).contains(&message) {
        0
    } else if message <= next {
        2
    } else {
        1
    };
    (next, status)
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
#[repr(i32)]
pub enum InboxChange {
    Ignore = 0,
    CountOnly = 1,
    WithMarker = 2,
}

/// A legacy count invalidates the current boundary but never erases its
/// ordering floor. An exact boundary movement matters even at zero unread.
pub fn inbox(
    prior: i64,
    floor: Option<i64>,
    current: bool,
    next: i64,
    marker: Option<i64>,
) -> InboxChange {
    use InboxChange::*;
    if next < 0 {
        return Ignore;
    }
    match marker {
        Some(id) if id < floor.unwrap_or(0) => Ignore,
        Some(_) if current && marker == floor && next == prior => Ignore,
        Some(_) => WithMarker,
        None if current || next != prior => CountOnly,
        None => Ignore,
    }
}

/// The manual reminder, mention and reaction totals are independent of
/// message receipts. Each update may change only its own field. The low
/// two 31-bit lanes hold nonnegative TDLib counts and bit 62 the reminder.
pub fn activity(
    prior: i64,
    event: u8,
    message: i64,
    mentions: i64,
    reactions: i64,
    marked: i64,
) -> i64 {
    let count = i64::from(i32::MAX);
    let mut next = prior.max(0);
    if matches!(event, 4 | 5) && !(1..=MAX_USER).contains(&message) {
        return next;
    }
    if matches!(event, 0 | 1) && matches!(marked, 0 | 1) {
        next = (next & !(1 << 62)) | (marked << 62);
    }
    if matches!(event, 0 | 2 | 4) && (0..=count).contains(&mentions) {
        next = (next & !count) | mentions;
    }
    if matches!(event, 0 | 3 | 5) && (0..=count).contains(&reactions) {
        next = (next & !(count << 31)) | (reactions << 31);
    }
    next
}

/// A group confirmation cannot silently expand, include the actor twice,
/// or hide a partial failure. Report failures in the original review order.
pub fn invites(actor: i64, contacts: &[i64], failed: &[i64], out: &mut [u32]) -> Option<usize> {
    if !(1..=MAX_USER).contains(&actor)
        || contacts.len() > MAX_CONTACTS
        || failed.len() > contacts.len()
        || out.len() < failed.len()
    {
        return None;
    }
    let mut unmatched: BTreeSet<_> = failed.iter().copied().collect();
    if unmatched.len() != failed.len() {
        return None;
    }
    let mut unique = BTreeSet::new();
    let mut count = 0;
    for (i, &id) in contacts.iter().enumerate() {
        if id == actor || !(1..=MAX_USER).contains(&id) || !unique.insert(id) {
            return None;
        }
        if unmatched.remove(&id) {
            out[count] = i as u32;
            count += 1;
        }
    }
    unmatched.is_empty().then_some(count)
}

pub const BRIDGE_WINDOW: usize = 200;
pub const BRIDGE_BATCH: usize = 50;
pub const BRIDGE_HEADER: usize = 4;
pub const BRIDGE_UNREAD: u32 = 1 << 8;

/// Mark the last item of each outbound envelope. The input is the encoded
/// byte length of each immutable event, without the wrapper or commas.
/// A single event larger than a custom budget still travels on its own.
pub fn bridge_batches(lengths: &[u32], limit: usize, budget: u32) -> Option<i64> {
    const SHELL: u64 = br#"{"type":"tgx","items":[]}"#.len() as u64;
    if !(1..=BRIDGE_BATCH).contains(&lengths.len())
        || !(1..=BRIDGE_BATCH).contains(&limit)
        || budget == 0
    {
        return None;
    }
    let mut ends = 1_i64 << (lengths.len() - 1);
    let mut used = SHELL;
    let mut rows = 0;
    for (index, &size) in lengths.iter().enumerate() {
        if size == 0 {
            return None;
        }
        let bytes = u64::from(size);
        if rows != 0 && (rows == limit || used + 1 + bytes > u64::from(budget)) {
            ends |= 1_i64 << (index - 1);
            rows = 0;
            used = SHELL;
        }
        used += bytes + u64::from(rows != 0);
        rows += 1;
    }
    Some(ends)
}

/// Merge an existing inbox with one ordered delivery. Rows hold timestamp,
/// two decimal identity words and flags (outgoing, prior unread, has title).
/// The upper identity word includes the original digit count; legacy leading
/// zeroes remain distinct. Message text and display labels stay with TDLib.
pub fn bridge(
    rows: &[[i64; 4]],
    retained: usize,
    legacy_unread: Option<usize>,
    output: &mut [u32],
) -> Option<usize> {
    const OUTGOING: i64 = 1;
    const UNREAD: i64 = 2;
    const HAS_TITLE: i64 = 4;
    const BASE: i64 = 10_000_000_000;
    if retained > BRIDGE_WINDOW
        || retained > rows.len()
        || rows.len() - retained > BRIDGE_BATCH
        || output.len() < rows.len() + BRIDGE_HEADER
        || rows.iter().any(|r| {
            !(BASE..21 * BASE).contains(&r[1]) || !(0..BASE).contains(&r[2]) || r[3] & !7 != 0
        })
    {
        return None;
    }
    let id = |i: usize| (rows[i][1], rows[i][2]);
    let key = |i: usize| (rows[i][0], id(i));
    let incoming = |i: usize| rows[i][3] & OUTGOING == 0;
    let mut ids = BTreeSet::new();
    let mut order = Vec::with_capacity(rows.len());
    let mut unread = [false; BRIDGE_WINDOW + BRIDGE_BATCH];
    for (i, row) in rows.iter().take(retained).enumerate() {
        if ids.insert(id(i)) {
            order.push(i);
            unread[i] = legacy_unread.is_none() && incoming(i) && row[3] & UNREAD != 0;
        }
    }
    order.sort_unstable_by_key(|&i| key(i));
    if let Some(count) = legacy_unread {
        for &i in order.iter().rev().filter(|&&i| incoming(i)).take(count) {
            unread[i] = true;
        }
    }

    // Existing capacity and first-seen rules apply at each delivery, even
    // when an evicted identity reappears later in the same envelope.
    output[..BRIDGE_HEADER].fill(0);
    for (i, row) in rows.iter().enumerate().skip(retained) {
        let full = order.len() == BRIDGE_WINDOW;
        if full && key(i) <= key(order[0]) || !ids.insert(id(i)) {
            continue;
        }
        let at = order.partition_point(|&j| key(j) < key(i));
        unread[i] = incoming(i);
        output[0] += 1;
        if at == order.len() {
            if row[3] & HAS_TITLE != 0 {
                output[1] = i as u32 + 1;
            }
            output[2] = i as u32 + 1;
        } else if incoming(i) {
            output[3] = 1;
        }
        order.insert(at, i);
        if full {
            ids.remove(&id(order.remove(0)));
        }
    }
    for (slot, &i) in output[BRIDGE_HEADER..].iter_mut().zip(&order) {
        *slot = i as u32 | if unread[i] { BRIDGE_UNREAD } else { 0 };
    }
    Some(order.len())
}

/// A review and recheck each contain the chat ID (zero before access),
/// flags, and remaining seconds of any temporary read access. Low bits
/// identify a basic group, supergroup or channel. Bits 2, 3 and 4 indicate
/// public, approval required and verified. Higher flags including paid and
/// unsafe invitations are ineligible. No invitation material crosses FFI.
pub fn invite_review(input: &[i64; 9]) -> u8 {
    let &[
        chat,
        flags,
        grant,
        fresh,
        rights,
        remaining,
        elapsed_ms,
        event,
        result,
    ] = input;
    if !(-MAX_USER..=0).contains(&chat)
        || chat != fresh
        || flags != rights
        || !(1..=31).contains(&flags)
        || flags & 3 == 0
        || flags & 3 == 1 && flags & 4 != 0
        || !(0..=i32::MAX as i64).contains(&grant)
        || !(0..=grant).contains(&remaining)
        || !(0..60_000).contains(&elapsed_ms)
        || grant > 0
            && (chat == 0
                || remaining == 0
                || elapsed_ms >= grant * 1_000
                || (grant - remaining) * 1_000 > elapsed_ms + 1_000)
    {
        return 0;
    }
    match event {
        0 if result == 0 => 1, // eligible for review or one submission
        1 if flags & 8 == 0
            && (-MAX_USER..0).contains(&result)
            && (chat == 0 || chat == result) =>
        {
            2
        } // joined
        2 if flags & 8 != 0 && result == 0 => 3, // requested only
        _ => 0,
    }
}

/// A single basic-group add can explicitly request no forwarded history.
/// Supergroups support up to 20 users per operation. The caller must
/// obtain both group defaults and the current viewer's fresh status.
pub fn invite_limit(supergroup: bool, role: u8, defaults: bool, individual: bool) -> u8 {
    match role {
        1 if defaults => {}
        2 if defaults && individual => {}
        3 if individual => {}
        4 => {}
        _ => return 0,
    }
    if supergroup { 20 } else { 1 }
}

pub const MAX_MEMBERS: usize = 200;

/// Project TDLib member search results without admitting departed members,
/// anonymous chat senders or the viewer as private dialog destinations.
/// Roles: 1 member, 2 restricted member, 3 administrator, 4 owner.
/// Disagreeing rows for the same identity invalidate the result.
pub fn members(
    actor: i64,
    viewer: u8,
    channel: bool,
    rows: &[[i64; 2]],
    out: &mut [u32],
) -> Option<usize> {
    if !(1..=MAX_USER).contains(&actor)
        || !(1..=4).contains(&viewer)
        || (channel && viewer < 3)
        || rows.len() > MAX_MEMBERS
        || out.len() < rows.len()
    {
        return None;
    }
    let mut seen = std::collections::BTreeMap::new();
    let mut length = 0;
    for (index, &[id, role]) in rows.iter().enumerate() {
        if !(1..=MAX_USER).contains(&id) {
            continue;
        }
        if id == actor && role != i64::from(viewer) {
            return None;
        }
        if let Some(previous) = seen.insert(id, role) {
            if previous != role {
                return None;
            }
            continue;
        }
        if id == actor || !(1..=4).contains(&role) {
            continue;
        }
        out[length] = index as u32;
        length += 1;
    }
    Some(length)
}

pub const NOTICE_LIMIT: usize = 256;

/// Two bounded queues for a single login. Newest entries come first. The
/// platform owns tokens, presentation and dismissal, never this replay state.
pub struct NoticeReplay<'a> {
    groups: &'a mut [[i64; 2]],
    withdrawn: &'a mut [[i64; 2]],
}

#[derive(Debug, PartialEq, Eq)]
pub struct NoticeDecision {
    pub remove_prior: bool,
    pub offer: Option<usize>,
}

fn remember(queue: &mut [[i64; 2]], at: Option<usize>, pair: [i64; 2]) {
    let end = at.unwrap_or(queue.len() - 1);
    queue.copy_within(..end, 1);
    queue[0] = pair;
}

impl<'a> NoticeReplay<'a> {
    pub fn from_state(state: &'a mut [[i64; 2]]) -> Option<Self> {
        if state.len() != 2 * NOTICE_LIMIT {
            return None;
        }
        let (groups, withdrawn) = state.split_at_mut(NOTICE_LIMIT);
        Some(Self { groups, withdrawn })
    }

    /// Retire changed or removed notification IDs even if the corresponding
    /// announcement has not arrived yet. Consume one batch before checking
    /// display permissions, so later opt-in cannot replay old notifications.
    pub fn observe(
        &mut self,
        group: i64,
        prior: i64,
        added: &[i64],
        removed: &[i64],
    ) -> Option<NoticeDecision> {
        let valid = |id: i64| (1..=i32::MAX as i64).contains(&id);
        if !valid(group) || added.len() > NOTICE_LIMIT || removed.len() > NOTICE_LIMIT {
            return None;
        }
        let at = self.groups.iter().position(|row| row[0] == group);
        let old = at.map_or(0, |i| self.groups[i][1]);
        let mut high = old;
        let mut remove_prior = false;
        for &id in removed {
            if valid(id) {
                high = high.max(id);
                remove_prior |= id == prior;
            }
        }
        let mut offer = None;
        for (index, &id) in added.iter().enumerate() {
            if !valid(id) {
                continue;
            }
            if id > high {
                high = id;
                offer = Some(index);
            } else if id == high {
                // A duplicated ID cannot select one of two possible payloads.
                offer = None;
            }
        }
        if high > old {
            remember(self.groups, at, [group, high]);
        }
        Some(NoticeDecision {
            remove_prior,
            offer,
        })
    }

    pub fn withdraw(&mut self, chat: i64, message: i64) {
        if !self.allowed(chat, message) {
            return;
        }
        remember(self.withdrawn, None, [chat, message]);
    }

    pub fn allowed(&self, chat: i64, message: i64) -> bool {
        chat != 0
            && (-MAX_USER..=MAX_USER).contains(&chat)
            && (1..=MAX_USER).contains(&message)
            && !self.withdrawn.contains(&[chat, message])
    }
}

pub const MAX_PHOTO_SIZES: usize = 16;
const MAX_PHOTO_BYTES: i64 = 20 * 1024 * 1024;

/// Confirm the exact media slot in an independent history window.
/// Rows contain chat, message, sender, creation and edit seconds, media
/// kind with outgoing bit 2, TDLib file identifier and advertised bytes.
/// Paths and message text remain in the login that received the rows.
pub fn history_media(expected: &[i64; 8], fresh: &[i64; 8]) -> bool {
    history_media_checked(expected, fresh, 1)
}

/// Extend the same history slot validation to voice notes and audio files.
pub fn history_media_v2(expected: &[i64; 8], fresh: &[i64; 8]) -> bool {
    history_media_checked(expected, fresh, 2)
}

/// Include documents with a positive save grant (bit 4) on both rows.
/// The caller separately verifies the current chat's external-open grant.
pub fn history_media_v3(expected: &[i64; 8], fresh: &[i64; 8]) -> bool {
    history_media_checked(expected, fresh, 3)
}

fn history_media_checked(expected: &[i64; 8], fresh: &[i64; 8], version: u8) -> bool {
    if expected != fresh {
        return false;
    }
    let &[chat, message, sender, date, edit, kind, file, size] = fresh;
    let limit = match kind {
        1 | 5 => MAX_PHOTO_BYTES,
        2 | 3 | 6 | 7 => 256 * 1024 * 1024,
        8 | 12 if version >= 2 => 64 * 1024 * 1024,
        9 | 13 if version >= 2 => 256 * 1024 * 1024,
        26 | 30 if version >= 3 => DOCUMENT_BYTES,
        _ => return false,
    };
    chat != 0
        && (-MAX_USER..=MAX_USER).contains(&chat)
        && (1..=MAX_USER).contains(&message)
        && sender != 0
        && (-MAX_USER..=MAX_USER).contains(&sender)
        && (1..=i32::MAX as i64).contains(&date)
        && (edit == 0 || (date..=i32::MAX as i64).contains(&edit))
        && (1..=i32::MAX as i64).contains(&file)
        && (1..=limit).contains(&size)
}

/// Select by pixel area, breaking ties by bytes then TDLib order. Dimensions
/// are both zero on legacy rows without geometry. Bound size and geometry
/// again on the actual local file before decoding.
pub fn photo(rows: &[[i64; 4]]) -> Option<usize> {
    if rows.len() > MAX_PHOTO_SIZES {
        return None;
    }
    rows.iter()
        .enumerate()
        .filter_map(|(index, &[id, bytes, width, height])| {
            if !(1..=i32::MAX as i64).contains(&id)
                || !(0..=MAX_PHOTO_BYTES).contains(&bytes)
                || !(0..=16384).contains(&width)
                || !(0..=16384).contains(&height)
                || (width == 0) != (height == 0)
                || width * height > 40_000_000
            {
                return None;
            }
            Some((width * height, bytes, index))
        })
        .max()
        .map(|(_, _, i)| i)
}

pub const MAX_MOVIE_BYTES: usize = 4 * 1024 * 1024;

fn be32(bytes: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_be_bytes(bytes.get(at..at + 4)?.try_into().ok()?))
}

fn be64(bytes: &[u8], at: usize) -> Option<u64> {
    Some(u64::from_be_bytes(bytes.get(at..at + 8)?.try_into().ok()?))
}

struct MovieBoxes(usize);

impl MovieBoxes {
    fn next<'a>(&mut self, data: &mut &'a [u8]) -> Option<(&'a [u8], &'a [u8])> {
        self.0 = self.0.checked_sub(1)?;
        let (header, end) = match be32(data, 0)? {
            0 => (8, data.len()),
            1 => (16, usize::try_from(be64(data, 8)?).ok()?),
            n => (8, n as usize),
        };
        let kind = data.get(4..8)?;
        let body = data.get(header..end)?;
        *data = data.get(end..)?;
        Some((kind, body))
    }

    fn handler<'a>(&mut self, mut media: &'a [u8]) -> Option<&'a [u8]> {
        let mut handler = None;
        while !media.is_empty() {
            let (kind, body) = self.next(&mut media)?;
            if kind == b"hdlr" && handler.replace(body.get(8..12)?).is_some() {
                return None;
            }
        }
        handler
    }

    fn track<'a>(&mut self, mut track: &'a [u8]) -> Option<(&'a [u8], &'a [u8])> {
        let mut header = None;
        let mut handler = None;
        while !track.is_empty() {
            let (kind, body) = self.next(&mut track)?;
            match kind {
                b"tkhd" if header.replace(body).is_some() => return None,
                b"mdia" if handler.replace(self.handler(body)?).is_some() => return None,
                _ => {}
            }
        }
        Some((header?, handler?))
    }
}

fn movie_seconds(bytes: &[u8]) -> Option<u32> {
    let (at, ticks) = match bytes.first()? {
        0 if bytes.len() >= 100 => {
            let ticks = be32(bytes, 16)?;
            if ticks == u32::MAX {
                return None;
            }
            (12, u64::from(ticks))
        }
        1 if bytes.len() >= 112 => (20, be64(bytes, 24)?),
        _ => return None,
    };
    let scale = u64::from(be32(bytes, at)?);
    if scale == 0 || ticks == 0 {
        return None;
    }
    let seconds = ticks.div_ceil(scale);
    (seconds <= i32::MAX as u64).then_some(seconds as u32)
}

fn movie_dimensions(bytes: &[u8]) -> Option<[u32; 2]> {
    let at = match bytes.first()? {
        0 => 40,
        1 => 52,
        _ => return None,
    };
    let width = be32(bytes, at + 36)?;
    let height = be32(bytes, at + 40)?;
    if (width | height) & 0xffff != 0 {
        return None;
    }
    let (w, h) = (width >> 16, height >> 16);
    if w == 0 || h == 0 || w > 16384 || h > 16384 || w * h > 40_000_000 {
        return None;
    }
    // ISO tkhd transformations use 16.16 fixed-point scale and 2.30
    // perspective. Accept orthogonal rotations only, ignoring translation.
    if be32(bytes, at + 8)? != 0 || be32(bytes, at + 20)? != 0 || be32(bytes, at + 32)? != 1 << 30 {
        return None;
    }
    let a = be32(bytes, at)? as i32;
    let b = be32(bytes, at + 4)? as i32;
    let c = be32(bytes, at + 12)? as i32;
    let d = be32(bytes, at + 16)? as i32;
    match (a, b, c, d) {
        (65536, 0, 0, 65536) | (-65536, 0, 0, -65536) => Some([w, h]),
        (0, 65536, -65536, 0) | (0, -65536, 65536, 0) => Some([h, w]),
        _ => None,
    }
}

/// Read a bounded, unfragmented MP4 moov payload. Return whole seconds
/// rounded up and the single enabled video track's displayed dimensions.
/// Samples, external references and codec configuration are never opened.
pub fn video(mut movie: &[u8]) -> Option<[u32; 3]> {
    if movie.len() > MAX_MOVIE_BYTES {
        return None;
    }
    let mut boxes = MovieBoxes(2048);
    let mut seconds = None;
    let mut dimensions = None;
    while !movie.is_empty() {
        let (kind, body) = boxes.next(&mut movie)?;
        match kind {
            b"mvex" => return None,
            b"mvhd" if seconds.replace(movie_seconds(body)?).is_some() => return None,
            b"trak" => {
                let (header, handler) = boxes.track(body)?;
                if handler == b"vide"
                    && header.get(3)? & 1 == 1
                    && dimensions.replace(movie_dimensions(header)?).is_some()
                {
                    return None;
                }
            }
            _ => {}
        }
    }
    let [width, height] = dimensions?;
    Some([seconds?, width, height])
}

pub const MAX_RULE_UNITS: usize = 65_536;
const MAX_PATTERN: usize = 200;

#[derive(Debug, PartialEq, Eq)]
pub enum RuleResult {
    Blocked,
    Unchanged,
    Replaced(Vec<u16>),
}

fn take_literal<'a>(input: &mut &'a [u16], empty: bool) -> Option<&'a [u16]> {
    let (&count, tail) = input.split_first()?;
    let size = count as usize;
    if size > MAX_PATTERN || (!empty && size == 0) || size > tail.len() {
        return None;
    }
    let (word, rest) = tail.split_at(size);
    *input = rest;
    Some(word)
}

pub const MAX_SEARCH_UNITS: usize = 131_072;
const MAX_QUERY: usize = 512;

/// Prefix table for a folded query, reused for all fields in a search page.
struct Literal<'a> {
    needle: &'a [u16],
    prefix: [u16; MAX_QUERY],
}

impl<'a> Literal<'a> {
    fn new(needle: &'a [u16]) -> Self {
        debug_assert!(!needle.is_empty() && needle.len() <= MAX_QUERY);
        let mut prefix = [0; MAX_QUERY];
        let mut matched = 0;
        for i in 1..needle.len() {
            while matched > 0 && needle[i] != needle[matched] {
                matched = prefix[matched - 1] as usize;
            }
            if needle[matched] == needle[i] {
                matched += 1;
            }
            prefix[i] = matched as u16;
        }
        Self { needle, prefix }
    }

    /// Non-overlapping literal occurrences, linear even for repeated prefixes.
    fn matches<'b>(&'b self, text: &'b [u16]) -> impl Iterator<Item = usize> + 'b {
        let mut matched = 0;
        text.iter().enumerate().filter_map(move |(i, &ch)| {
            while matched > 0 && ch != self.needle[matched] {
                matched = self.prefix[matched - 1] as usize;
            }
            if ch == self.needle[matched] {
                matched += 1;
            }
            if matched != self.needle.len() {
                return None;
            }
            matched = 0;
            Some(i + 1 - self.needle.len())
        })
    }
}

/// Search at most 32 visible rows. Each record has media kind (2-6, or 0
/// for other), outgoing bit 3, text and filename lengths, then both fields.
/// A hit cannot cross a field or row boundary. The host owns case folding.
pub fn search(input: &[u16], query: usize, count: usize, filter: u8) -> Option<u32> {
    if input.len() > MAX_SEARCH_UNITS
        || query > MAX_QUERY
        || query > input.len()
        || !(1..=32).contains(&count)
        || filter > 6
    {
        return None;
    }
    let (needle, mut rest) = input.split_at(query);
    let matcher = (!needle.is_empty()).then(|| Literal::new(needle));
    let mut result = 0;
    for index in 0..count {
        let &[flags, body, name, ref tail @ ..] = rest else {
            return None;
        };
        let kind = flags & 7;
        if flags > 15 || kind == 1 || kind == 7 {
            return None;
        }
        let size = body as usize + name as usize;
        if size > tail.len() {
            return None;
        }
        let (fields, next) = tail.split_at(size);
        rest = next;
        let included = match filter {
            0 => true,
            1 => flags & 8 != 0,
            value => u16::from(value) == kind,
        };
        if !included {
            continue;
        }
        let (text, file) = fields.split_at(body as usize);
        if matcher
            .as_ref()
            .is_none_or(|m| m.matches(text).next().is_some() || m.matches(file).next().is_some())
        {
            result |= 1u32 << index;
        }
    }
    rest.is_empty().then_some(result)
}

/// The host supplies UTF-16 lowercasing to preserve its exact Unicode
/// behavior. A rule record begins with the number of blocking literals,
/// followed by length-prefixed literals and ordered replacement triples
/// (needle, insertion, lowercased insertion).
pub fn rules(folded: &[u16], original: Option<&[u16]>, program: &[u16]) -> Option<RuleResult> {
    use RuleResult::*;
    if folded.len() > MAX_RULE_UNITS
        || original.is_some_and(|text| text.len() != folded.len())
        || program.len() > MAX_RULE_UNITS
    {
        return None;
    }
    let (&blocks, mut rest) = program.split_first()?;
    if blocks > 200 {
        return None;
    }
    for _ in 0..blocks {
        let word = take_literal(&mut rest, false)?;
        if Literal::new(word).matches(folded).next().is_some() {
            return Some(Blocked);
        }
    }
    let Some(original) = original else {
        return Some(Unchanged);
    };
    let mut current = std::borrow::Cow::Borrowed(original);
    let mut lower = std::borrow::Cow::Borrowed(folded);
    let mut replacements = 0;
    while !rest.is_empty() {
        replacements += 1;
        if replacements > 100 {
            return None;
        }
        let needle = take_literal(&mut rest, false)?;
        let insertion = take_literal(&mut rest, true)?;
        let inserted_lower = take_literal(&mut rest, true)?;
        if insertion.len() != inserted_lower.len() {
            return None;
        }
        let mut start = 0;
        let mut output = Vec::new();
        let mut next_lower = Vec::new();
        for at in Literal::new(needle).matches(&lower) {
            if output.len() + (at - start) + insertion.len() > MAX_RULE_UNITS {
                return Some(Blocked);
            }
            output.extend_from_slice(&current[start..at]);
            output.extend_from_slice(insertion);
            next_lower.extend_from_slice(&lower[start..at]);
            next_lower.extend_from_slice(inserted_lower);
            start = at + needle.len();
        }
        if start != 0 {
            if output.len() + current.len() - start > MAX_RULE_UNITS {
                return Some(Blocked);
            }
            output.extend_from_slice(&current[start..]);
            next_lower.extend_from_slice(&lower[start..]);
            current = std::borrow::Cow::Owned(output);
            lower = std::borrow::Cow::Owned(next_lower);
        }
    }
    Some(match current {
        std::borrow::Cow::Borrowed(_) => Unchanged,
        std::borrow::Cow::Owned(result) => Replaced(result),
    })
}

pub const MAX_SESSIONS: usize = 256;

/// Validate a complete TDLib device list before exposing any logout
/// action. Each row is (session identifier, last active time, current).
/// Signed IDs are opaque and zero is reserved for a current session.
pub fn sessions(rows: &[[i64; 3]], indices: &mut [u32]) -> Option<usize> {
    if rows.is_empty() || rows.len() > MAX_SESSIONS || rows.len() > indices.len() {
        return None;
    }
    let mut ids = BTreeSet::new();
    let mut current = 0;
    for (i, &[id, last, local]) in rows.iter().enumerate() {
        if !(0..=i32::MAX as i64).contains(&last)
            || !(0..=1).contains(&local)
            || (local == 0 && id == 0)
            || !ids.insert(id)
        {
            return None;
        }
        current += local;
        indices[i] = i as u32;
    }
    if current != 1 {
        return None;
    }
    indices[..rows.len()].sort_unstable_by_key(|&i| {
        let [_, last, local] = rows[i as usize];
        (std::cmp::Reverse((local, last)), i)
    });
    Some(rows.len())
}

pub const MAX_UNREAD_ROWS: usize = 100;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Unread {
    Invalid,
    Older,
    Missing,
    NoIncoming,
    Candidate(usize),
}

/// A descending page may be extended once. Require the exact read marker.
/// Stop on the first incoming row, including a deleted or hidden one. The
/// view must then verify that row still exists and is visible.
pub fn unread(marker: i64, ids: &[i64], outgoing: &[u8]) -> Unread {
    if marker <= 0
        || ids.is_empty()
        || ids.len() > MAX_UNREAD_ROWS
        || ids.len() != outgoing.len()
        || ids[ids.len() - 1] <= 0
        || ids.windows(2).any(|p| p[0] <= p[1])
        || outgoing.iter().any(|&flag| flag > 1)
    {
        return Unread::Invalid;
    }
    if ids[ids.len() - 1] > marker {
        return Unread::Older;
    }
    let Some(at) = ids.iter().position(|&id| id == marker) else {
        return Unread::Missing;
    };
    outgoing[..at]
        .iter()
        .rposition(|&flag| flag == 0)
        .map_or(Unread::NoIncoming, Unread::Candidate)
}

pub const MAX_AMPLITUDES: usize = 256;
pub const WAVEFORM_BYTES: usize = 63;

/// Downsample a recorder envelope to at most 100 peak bars. Telegram packs
/// 5-bit amplitudes consecutively, starting at the low bit of each byte.
pub fn waveform(input: &[u8], output: &mut [u8]) -> Option<usize> {
    let count = input.len().min(100);
    let bytes = (count * 5).div_ceil(8);
    if input.len() > MAX_AMPLITUDES || output.len() < bytes {
        return None;
    }
    output[..bytes].fill(0);
    for bar in 0..count {
        let start = bar * input.len() / count;
        let end = (bar + 1) * input.len() / count;
        let peak = *input[start..end].iter().max()? >> 3;
        let byte = bar * 5 / 8;
        let shift = bar * 5 % 8;
        output[byte] |= peak << shift;
        if shift > 3 {
            output[byte + 1] |= peak >> (8 - shift);
        }
    }
    Some(bytes)
}

const DOCUMENT_BYTES: i64 = 512 << 20;
const DOWNLOAD_RESERVE: i64 = 128 << 20;
pub const MAX_TRANSFERS: usize = 2000;

/// One document into this login's files directory. A pending transfer
/// contributes its full size until TDLib reports the bytes already on disk.
/// The caller supplies one row per distinct active or pending file ID.
pub fn download_budget(
    file: i64,
    bytes: i64,
    free: i64,
    total: i64,
    reserve: bool,
    transfers: &[[i64; 3]],
) -> bool {
    let ids = 1..=i32::MAX as i64;
    if !ids.contains(&file)
        || !(1..=DOCUMENT_BYTES).contains(&bytes)
        || !(bytes..=total).contains(&free)
        || transfers.len() >= MAX_TRANSFERS
    {
        return false;
    }
    let mut left = free - bytes;
    for &[id, size, done] in transfers {
        if id == file || !ids.contains(&id) || size <= 0 || !(0..=size).contains(&done) {
            return false;
        }
        let remaining = size - done;
        if remaining > left {
            return false;
        }
        left -= remaining;
    }
    left >= DOWNLOAD_RESERVE && (!reserve || left >= total / 10 + i64::from(total % 10 != 0))
}

/// Admit one Android read-only viewing copy. Only a fixed suffix from the
/// message name crosses this boundary. Cache usage includes prior grants.
pub fn document(extension: &[u8], bytes: i64, occupied: i64, count: i64, free: i64) -> bool {
    (0..8).contains(&count)
        && (1..=DOCUMENT_BYTES).contains(&bytes)
        && (0..=DOCUMENT_BYTES - bytes).contains(&occupied)
        && free >= bytes + DOWNLOAD_RESERVE
        && view_suffix(extension)
}

/// Desktop opens the validated original directly. Keep the same list of
/// viewer file types, without applying a temporary-copy quota.
pub fn view_suffix(extension: &[u8]) -> bool {
    matches!(
        extension,
        b"pdf"
            | b"txt"
            | b"csv"
            | b"rtf"
            | b"doc"
            | b"docx"
            | b"odt"
            | b"xls"
            | b"xlsx"
            | b"ods"
            | b"ppt"
            | b"pptx"
            | b"odp"
            | b"epub"
            | b"jpg"
            | b"jpeg"
            | b"png"
            | b"webp"
            | b"gif"
            | b"mp3"
            | b"wav"
            | b"ogg"
            | b"opus"
            | b"m4a"
            | b"flac"
            | b"mp4"
            | b"webm"
            | b"mov"
            | b"mkv"
            | b"zip"
            | b"7z"
    )
}

/// Discussion rows are [linked chat, message, topic]. A channel's own
/// message IDs never enter the linked group's cursor. The forwarded root
/// marks the end of the page and is not itself a comment.
pub fn discussion(chat: i64, root: i64, before: i64, rows: &[[i64; 3]]) -> Option<(bool, i64)> {
    if rows.len() > 50
        || !(-MAX_USER..0).contains(&chat)
        || !(1..=MAX_USER).contains(&root)
        || (before != 0 && !(root + 1..=MAX_USER).contains(&before))
    {
        return None;
    }
    let mut previous = MAX_USER + 1;
    for &[peer, id, topic] in rows {
        if peer != chat
            || id < root
            || id >= previous
            || (before > 0 && id > before)
            || (topic != root && !(id == root && topic == 0))
        {
            return None;
        }
        previous = id;
    }
    let skip = rows.first().is_some_and(|row| row[1] == before);
    let next = if rows.len() == usize::from(skip) || previous == root {
        0
    } else {
        previous
    };
    Some((skip, next))
}

/// Identify a bounded local audio header before invoking the platform player.
/// Values are 1 for Ogg Opus/Vorbis, 2 for WAVE, 3 for FLAC, 4 for MPEG-1
/// Layer III and zero for unsupported input (including text playlists).
pub fn audio(header: &[u8], total_bytes: i64) -> u8 {
    if !(12..=4096).contains(&header.len()) || total_bytes < header.len() as i64 {
        return 0;
    }
    let le16 = |at| u16::from_le_bytes([header[at], header[at + 1]]);
    let le32 =
        |at| u32::from_le_bytes([header[at], header[at + 1], header[at + 2], header[at + 3]]);
    match &header[..4] {
        b"OggS" if header.len() >= 28 && header[4] == 0 && header[5] == 2 && header[26] > 0 => {
            let at = 27 + usize::from(header[26]);
            let Some(packet) = header.get(at..at + usize::from(header[27])) else {
                return 0;
            };
            let opus = packet.len() >= 19
                && packet.starts_with(b"OpusHead")
                && packet[8] == 1
                && (1..=8).contains(&packet[9]);
            let vorbis = packet.len() >= 30
                && packet.starts_with(b"\x01vorbis\0\0\0\0")
                && (1..=8).contains(&packet[11]);
            u8::from(opus || vorbis)
        }
        b"RIFF"
            if header.len() >= 44
                && &header[8..16] == b"WAVEfmt "
                && (16..=40).contains(&le32(16))
                && matches!(le16(20), 1 | 3)
                && (1..=8).contains(&le16(22))
                && (8000..=384000).contains(&le32(24))
                && matches!(le16(34), 8 | 16 | 24 | 32)
                && i64::from(le32(4)) + 8 == total_bytes =>
        {
            2
        }
        b"fLaC"
            if header.len() >= 42
                && header[4] & 127 == 0
                && header[5..8] == [0, 0, 34]
                && u16::from_be_bytes([header[8], header[9]]) >= 16
                && (header[18] != 0 || header[19] != 0 || header[20] >= 16) =>
        {
            3
        }
        _ if header[0] == 255 && header[1] & 254 == 250 => {
            let kbps = [
                0usize, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0,
            ][usize::from(header[2] >> 4)];
            let rate = [44100, 48000, 32000, 0][usize::from((header[2] >> 2) & 3)];
            if kbps == 0 || rate == 0 {
                return 0;
            }
            let at = 144000 * kbps / rate + usize::from((header[2] >> 1) & 1);
            if header.len() >= at + 4
                && header[at] == 255
                && header[at + 1] & 254 == 250
                && (header[at + 2] & 12) == (header[2] & 12)
                && (1..=14).contains(&(header[at + 2] >> 4))
            {
                4
            } else {
                0
            }
        }
        _ => 0,
    }
}

#[cfg(test)]
mod dialog_tests {
    use super::*;
    #[test]
    fn audio_headers_require_real_stream_markers_before_local_playback() {
        let mut ogg = [0u8; 47];
        ogg[..4].copy_from_slice(b"OggS");
        ogg[5] = 2;
        ogg[26] = 1;
        ogg[27] = 19;
        ogg[28..36].copy_from_slice(b"OpusHead");
        ogg[36] = 1;
        ogg[37] = 2;
        assert_eq!(audio(&ogg, 47), 1);
        for end in 0..ogg.len() {
            assert_eq!(audio(&ogg[..end], 47), 0);
        }
        ogg[26] = 255;
        assert_eq!(audio(&ogg, 47), 0);
        let mut frames = [0; 512];
        frames[..4].copy_from_slice(&[255, 251, 144, 0]);
        assert_eq!(audio(&frames, 1024), 0);
        frames[417..421].copy_from_slice(&[255, 251, 144, 0]);
        assert_eq!(audio(&frames, 1024), 4);
        assert_eq!(audio(&frames, 1), 0);
        assert_eq!(audio(b"#EXTM3U\nnot audio", 100), 0);
    }

    #[test]
    fn comment_pages_are_confined_to_a_single_linked_chat_and_topic() {
        let page = |before, rows: &[[i64; 3]]| discussion(-9, 7, before, rows);
        assert_eq!(page(0, &[[-9, 11, 7], [-9, 10, 7]]), Some((false, 10)));
        assert_eq!(
            page(10, &[[-9, 10, 7], [-9, 8, 7], [-9, 7, 0]]),
            Some((true, 0))
        );
        assert_eq!(page(8, &[[-9, 8, 7]]), Some((true, 0)));
        assert_eq!(page(0, &[]), Some((false, 0)));
        for row in [
            [-8, 10, 7],
            [-9, 10, 8],
            [-9, 6, 7],
            [-9, 10, 0],
            [-9, 11, 7],
        ] {
            assert_eq!(page(10, &[row]), None);
        }
        assert_eq!(page(0, &[[-9, 9, 7], [-9, 9, 7]]), None);
        assert_eq!(page(7, &[]), None);
        assert_eq!(discussion(-9, i64::MAX, 0, &[]), None);
    }

    #[test]
    fn downloads_budget_outstanding_bytes_and_the_exact_volume_reserve() {
        let floor = 128 << 20;
        let total = 1024 << 20;
        let active = [[1, 200, 150], [2, 50, 0]];
        let fits = |free, rows: &[[i64; 3]]| download_budget(3, 20, free, total, true, rows);
        assert!(fits(floor + 120, &active));
        assert!(!fits(floor + 119, &active));
        assert!(fits(floor + 20, &[]));
        assert!(!fits(floor + 19, &[]));
        let volume = 20 * floor + 1;
        assert!(download_budget(3, 1, 2 * floor + 2, volume, true, &[]));
        assert!(!download_budget(3, 1, 2 * floor + 1, volume, true, &[]));
        assert!(download_budget(3, 1, floor + 1, volume, false, &[]));
        assert!(!download_budget(3, 1, floor, volume, false, &[]));
        for row in [
            [3, 1, 0],
            [0, 1, 0],
            [1, 0, 0],
            [1, 1, -1],
            [1, 1, 2],
            [1, i64::MAX, 0],
            [1, i64::MIN, 0],
        ] {
            assert!(!fits(total, &[row]));
        }
        assert!(!fits(total + 1, &[]));
        assert!(!fits(i64::MIN, &[]));
        assert!(!fits(total, &[[1, 1, 1]; MAX_TRANSFERS]));
        assert!(download_budget(
            3,
            DOCUMENT_BYTES,
            i64::MAX,
            i64::MAX,
            true,
            &[]
        ));
        assert!(!download_budget(
            3,
            DOCUMENT_BYTES + 1,
            total,
            total,
            false,
            &[]
        ));
        assert!(!download_budget(0, 1, total, total, true, &[]));
        assert!(!download_budget(3, 0, total, total, true, &[]));
    }

    #[test]
    fn documents_preserve_cache_reserve_and_reject_launchers() {
        let cap = 512 << 20;
        let reserve = 128 << 20;
        assert!(view_suffix(b"pdf"));
        assert!(!view_suffix(b"lnk"));
        assert!(!view_suffix(b"desktop"));
        assert!(document(b"pdf", cap, 0, 0, cap + reserve));
        assert!(document(b"7z", 1, cap - 1, 7, 1 + reserve));
        assert!(!document(b"pdf", 1, cap, 7, 1 + reserve));
        assert!(!document(b"docx", 1, 0, 7, reserve));
        assert!(!document(b"pdf", 1, 0, 8, 1 + reserve));
        assert!(!document(b"mp4", i64::MAX, 0, 0, i64::MAX));
        assert!(!document(b"mp4", 1, i64::MAX, 0, i64::MAX));
        for ext in [b"apk", b"exe", b"xjs", b"PDF", b"pkg", b"jar", b"url"] {
            assert!(!document(ext, 1, 0, 0, cap));
        }
    }

    #[test]
    fn search_start_includes_first_message_while_history_skips_the_anchor() {
        assert_eq!(cursor(10, None, &[10, 7, 5]), Some((true, 5)));
        assert_eq!(cursor(10, None, &[10]), Some((true, 0)));
        assert_eq!(cursor(10, None, &[]), Some((false, 0)));
        assert_eq!(cursor(10, Some(3), &[10, 7, 5]), Some((false, 3)));
        assert_eq!(cursor(0, Some(10), &[35, 14]), Some((false, 10)));
        assert_eq!(cursor(10, Some(0), &[]), Some((false, 0)));
        assert_eq!(cursor(10, Some(7), &[]), Some((false, 7)));
        for rows in [[10, 10], [9, 0], [11, 8], [6, 9], [MAX_USER + 1, 1]] {
            assert_eq!(cursor(10, None, &rows), None);
            assert_eq!(cursor(10, Some(0), &rows), None);
        }
        for next in [-1, 5, 9, 10, MAX_USER + 1] {
            assert_eq!(cursor(10, Some(next), &[9, 5]), None);
        }
        assert_eq!(cursor(0, None, &[5]), None);
        assert_eq!(cursor(10, Some(10), &[]), None);
        assert_eq!(cursor(0, Some(0), &[MAX_USER + 1]), None);
        let ids: Vec<_> = (1..=101).rev().collect();
        assert_eq!(cursor(0, Some(0), &ids), None);
        assert_eq!(cursor(0, Some(0), &ids[1..]), Some((false, 0)));
    }

    #[test]
    fn unread_activity_is_scoped_to_its_update_and_never_uses_a_receipt() {
        let start = activity(0, 0, 0, 3, 7, 1);
        assert_eq!(start, (1 << 62) | (7 << 31) | 3);
        assert_eq!(activity(start, 1, 0, 0, 0, 0), (7 << 31) | 3);
        assert_eq!(activity(start, 2, 0, 0, 0, 0), start - 3);
        assert_eq!(activity(start, 3, 0, 0, 2, 0), (1 << 62) | (2 << 31) | 3);
        assert_eq!(activity(start, 4, 43, 2, 0, 0), start - 1);
        assert_eq!(activity(start, 5, 43, 0, 0, 0), (1 << 62) | 3);
        for id in [-1, 0, MAX_USER + 1] {
            assert_eq!(activity(start, 4, id, 0, 0, 0), start);
            assert_eq!(activity(start, 5, id, 0, 0, 0), start);
        }
        let max = i64::from(i32::MAX);
        assert_eq!(activity(start, 0, 0, max, max, 1), i64::MAX);
        assert_eq!(activity(start, 0, 0, max + 1, -1, 2), start);
        assert_eq!(activity(start, 255, 1, 0, 0, 0), start);
    }

    #[test]
    fn reaction_choices_keep_removals_and_exclude_conflicting_premium_rows() {
        let rows = [[0, 0], [1, 1], [2, 1], [0, 2], [1, 2], [3, 1], [2, 1]];
        let mut out = [0; 7];
        assert_eq!(reactions(&rows, true, &mut out), Some(3));
        assert_eq!(&out[..3], &[0, 2, 3]);
        assert_eq!(reactions(&rows, false, &mut out), Some(1));
        assert_eq!(out[0], 0);
        assert_eq!(reactions(&[[1, 0]], true, &mut out), None);
        assert_eq!(reactions(&[[0, 3]], true, &mut out), None);
        assert_eq!(reactions(&[[0, 1]; 289], true, &mut [0; 289]), None);
    }

    #[test]
    fn invite_review_rejects_changed_grants_and_mixed_results() {
        let eligible = [-15, 2, 30, -15, 2, 29, 1_500, 0, 0];
        assert_eq!(invite_review(&eligible), 1);
        for (i, n) in [
            (0, 0),
            (1, 3),
            (2, 0),
            (3, -9),
            (4, 10),
            (5, 0),
            (5, 31),
            (5, 20),
            (6, -1),
            (6, 30_000),
            (7, 7),
            (8, -15),
        ] {
            let mut invalid = eligible;
            invalid[i] = n;
            assert_eq!(invite_review(&invalid), 0);
        }
        let check = |id, flags, ms, event, result| {
            invite_review(&[id, flags, 0, id, flags, 0, ms, event, result])
        };
        for flags in [0, 4, 5, 32 | 3, 64 | 2, -1] {
            assert_eq!(check(0, flags, 12, 0, 0), 0);
        }
        assert_eq!(check(0, 1, 60_000, 0, 0), 0);
        assert_eq!(check(0, 1, 59_999, 1, -87), 2);
        assert_eq!(check(-87, 3, 16, 1, -87), 2);
        assert_eq!(check(-87, 3, 16, 1, -92), 0);
        assert_eq!(check(0, 3, 16, 1, 1), 0);
        assert_eq!(check(0, 3, 16, 2, 0), 0);
        assert_eq!(check(0, 11, 16, 1, -87), 0);
        assert_eq!(check(0, 11, 16, 2, 0), 3);
    }

    #[test]
    fn invite_limit_requires_effective_role_and_room_rights() {
        assert_eq!(invite_limit(false, 4, false, false), 1);
        assert_eq!(invite_limit(true, 3, false, true), 20);
        assert_eq!(invite_limit(true, 3, true, false), 0);
        assert_eq!(invite_limit(true, 2, true, false), 0);
        assert_eq!(invite_limit(true, 2, false, true), 0);
        assert_eq!(invite_limit(true, 2, true, true), 20);
        assert_eq!(invite_limit(true, 1, true, false), 20);
        assert_eq!(invite_limit(true, 0, true, true), 0);
    }

    #[test]
    fn member_search_enforces_viewer_and_row_roles() {
        let mut out = [0; 6];
        let rows = [[1, 3], [7, 2], [9, 0], [7, 2], [8, 4], [-5, 3]];
        assert_eq!(members(1, 3, true, &rows, &mut out), Some(2));
        assert_eq!(&out[..2], &[1, 4]);
        assert_eq!(members(1, 1, true, &[], &mut []), None);
        assert_eq!(members(1, 1, false, &[], &mut []), Some(0));
        assert_eq!(members(1, 4, false, &rows, &mut out), None);
        assert_eq!(members(1, 1, false, &[[7, 1], [7, 0]], &mut out), None);
        assert_eq!(members(1, 1, false, &rows, &mut []), None);
    }

    #[test]
    fn search_is_field_scoped_and_preserves_input_order() {
        let page = [
            97, 98, 0, 1, 1, 97, 98, 12, 1, 2, 99, 97, 98, 2, 3, 0, 97, 98, 98,
        ];
        assert_eq!(search(&page, 2, 3, 0), Some(6));
        assert_eq!(search(&page, 2, 3, 1), Some(2));
        assert_eq!(search(&page, 2, 3, 2), Some(4));
        assert_eq!(search(&page, 2, 3, 4), Some(2));
        assert_eq!(search(&page, 2, 3, 6), Some(0));
        assert_eq!(search(&page[2..], 0, 3, 0), Some(7));
        assert_eq!(search(&page, 2, 2, 0), None);
        assert_eq!(search(&page[..page.len() - 1], 2, 3, 0), None);
        assert_eq!(search(&[0; 96], 0, 32, 0), Some(u32::MAX));
        assert_eq!(search(&[0; 99], 0, 33, 0), None);
    }

    #[test]
    fn notice_index_consumes_changes_before_delayed_delivery() {
        let mut state = [[0; 2]; 2 * NOTICE_LIMIT];
        let mut replay = NoticeReplay::from_state(&mut state).unwrap();
        assert_eq!(
            replay.observe(6, 5, &[6, 7], &[7, 5]),
            Some(NoticeDecision {
                remove_prior: true,
                offer: None
            })
        );
        assert_eq!(replay.observe(6, 0, &[7], &[]).unwrap().offer, None);
        assert_eq!(
            replay.observe(6, 0, &[8, 10, 9], &[]).unwrap().offer,
            Some(1)
        );
        assert_eq!(replay.observe(7, 0, &[10], &[]).unwrap().offer, Some(0));
        assert_eq!(replay.observe(6, 0, &[11, 11], &[]).unwrap().offer, None);
        assert_eq!(replay.observe(6, 0, &[11], &[]).unwrap().offer, None);
        assert_eq!(
            replay.observe(6, 0, &[i64::MAX, 12], &[]).unwrap().offer,
            Some(1)
        );
        replay.withdraw(-17, 42);
        assert!(!replay.allowed(-17, 42));
        assert!(replay.allowed(17, 42));
        assert!(!replay.allowed(0, 42));
        for n in 1..=NOTICE_LIMIT {
            replay.withdraw(-18, n as i64);
        }
        assert!(replay.allowed(-17, 42));
        assert!(!replay.allowed(-18, 1));
    }

    fn atom(tag: &[u8; 4], bytes: &[u8]) -> Vec<u8> {
        let len = (8 + bytes.len()) as u32;
        [len.to_be_bytes().as_slice(), tag, bytes].concat()
    }

    fn track(handler: &[u8; 4], rotated: bool) -> Vec<u8> {
        let mut header = vec![0u8; 84];
        header[3] = 1;
        if rotated {
            header[44..48].copy_from_slice(&65536i32.to_be_bytes());
            header[52..56].copy_from_slice(&(-65536i32).to_be_bytes());
        } else {
            header[40..44].copy_from_slice(&65536i32.to_be_bytes());
            header[56..60].copy_from_slice(&65536i32.to_be_bytes());
        }
        header[72] = 64;
        header[76..78].copy_from_slice(&1280u16.to_be_bytes());
        header[80..82].copy_from_slice(&720u16.to_be_bytes());
        let media = atom(b"hdlr", &[&[0; 8][..], handler].concat());
        atom(
            b"trak",
            &[atom(b"tkhd", &header), atom(b"mdia", &media)].concat(),
        )
    }

    #[test]
    fn bounded_movie_header_resolves_rotation_and_subsecond_duration() {
        let mut header = vec![0u8; 100];
        header[12..16].copy_from_slice(&1000u32.to_be_bytes());
        header[16..20].copy_from_slice(&2001u32.to_be_bytes());
        let picture = track(b"vide", true);
        let mut data = [
            atom(b"mvhd", &header),
            track(b"soun", false),
            picture.clone(),
        ]
        .concat();
        assert_eq!(video(&data), Some([3, 720, 1280]));
        for length in 0..data.len() {
            assert_eq!(video(&data[..length]), None);
        }
        data.extend_from_slice(&picture);
        assert_eq!(video(&data), None);
        for bad in [
            vec![0; 7],
            atom(b"mvex", &[]),
            atom(b"mvhd", &header),
            atom(b"free", &[]).repeat(2048),
        ] {
            let data = [atom(b"mvhd", &header), picture.clone(), bad].concat();
            assert_eq!(video(&data), None);
        }
        for (scale, ticks) in [(0u32, 1u32), (1000, 0), (1000, u32::MAX), (1, u32::MAX - 1)] {
            header[12..16].copy_from_slice(&scale.to_be_bytes());
            header[16..20].copy_from_slice(&ticks.to_be_bytes());
            assert_eq!(
                video(&[atom(b"mvhd", &header), picture.clone()].concat()),
                None
            );
        }
    }

    #[test]
    fn extended_movie_header_rejects_bad_box_lengths_and_matrix() {
        let mut bytes = vec![0; 112];
        bytes[0] = 1;
        bytes[20..24].copy_from_slice(&1000u32.to_be_bytes());
        bytes[24..32].copy_from_slice(&500u64.to_be_bytes());
        let mut data = [
            1u32.to_be_bytes().as_slice(),
            b"mvhd",
            &128u64.to_be_bytes(),
            &bytes,
            &track(b"vide", false),
        ]
        .concat();
        assert_eq!(video(&data), Some([1, 1280, 720]));
        data[128 + 16 + 3] = 0;
        assert_eq!(video(&data), None);
        data[128 + 16 + 3] = 1;
        data[128 + 16 + 40] = 1;
        assert_eq!(video(&data), None);
        data[128 + 16 + 40] = 0;
        for size in [0u64, 15, 127, 129, u64::MAX] {
            data[8..16].copy_from_slice(&size.to_be_bytes());
            assert_eq!(video(&data), None);
        }
    }

    #[test]
    fn choose_bounded_photo_by_resolution_before_encoded_size() {
        let variants = [
            [1, 20000, 50, 50],
            [2, 10000, 100, 100],
            [3, 30000, 0, 0],
            [0, 30000, 200, 200],
            [4, 30000, i64::MAX, i64::MAX],
            [5, 30000, 10000, 10000],
            [6, 21000000, 300, 300],
        ];
        assert_eq!(photo(&variants), Some(1));
        assert_eq!(photo(&variants[3..]), None);
        assert_eq!(photo(&[[1, 4000, 0, 0], [2, 8000, 0, 0]]), Some(1));
        assert_eq!(photo(&[[1, 2, 3, 4]; 17]), None);
    }

    #[test]
    fn literal_filters_preserve_unmatched_case_and_limit_intermediate_growth() {
        let u = |s: &str| s.encode_utf16().collect::<Vec<_>>();
        let literal = |s: &str| {
            let mut word = u(s);
            word.insert(0, word.len() as u16);
            word
        };
        let mut ruleset = vec![1];
        for s in ["secret", "aba", "Б", "б", "б", "YES", "yes"] {
            ruleset.extend(literal(s));
        }
        assert_eq!(
            rules(&u("secret"), None, &ruleset),
            Some(RuleResult::Blocked)
        );
        assert_eq!(
            rules(&u("ababa 🪶"), Some(&u("ABAbA 🪶")), &ruleset),
            Some(RuleResult::Replaced(u("YESbA 🪶")))
        );
        assert_eq!(rules(&u("tmp"), None, &[1, 0]), None);
        let mut expansion = vec![0];
        for s in ["a", &"B".repeat(200), &"b".repeat(200)] {
            expansion.extend(literal(s));
        }
        assert_eq!(
            rules(&u(&"a".repeat(400)), Some(&u(&"a".repeat(400))), &expansion),
            Some(RuleResult::Blocked)
        );
    }

    #[test]
    fn bridge_batches_count_encoded_rows_separators_and_envelope() {
        assert_eq!(bridge_batches(&[100, 200, 300], 3, 326), Some(0b110));
        assert_eq!(bridge_batches(&[100, 200, 300], 3, 325), Some(0b111));
        assert_eq!(bridge_batches(&[100, 200, 300], 2, 627), Some(0b110));
        assert_eq!(bridge_batches(&[100, 200, 300], 3, 627), Some(0b100));
        assert_eq!(bridge_batches(&[1, u32::MAX, 1], 3, u32::MAX), Some(0b111));
        assert_eq!(bridge_batches(&[1; 50], 1, 25), Some((1_i64 << 50) - 1));
        assert_eq!(bridge_batches(&[1; 50], 50, 124), Some(1_i64 << 49));
        assert_eq!(bridge_batches(&[1; 51], 50, 999), None);
        assert_eq!(bridge_batches(&[], 50, 999), None);
        assert_eq!(bridge_batches(&[1, 0], 50, 999), None);
        assert_eq!(bridge_batches(&[1], 51, 999), None);
        assert_eq!(bridge_batches(&[1], 0, 999), None);
        assert_eq!(bridge_batches(&[1], 50, 0), None);
    }

    #[test]
    fn bridged_batches_keep_identity_chronology_unread_and_title_source() {
        let r = |id, flags| [0, 10_000_000_000, id, flags];
        let rows = [r(4, 1), r(2, 0), r(2, 0), r(3, 0), r(5, 4), r(6, 1)];
        let mut out = [0; 10];
        assert_eq!(bridge(&rows, 3, Some(1), &mut out), Some(5));
        assert_eq!(&out[..4], &[3, 5, 6, 1]);
        assert_eq!(&out[4..9], &[257, 259, 0, 260, 5]);
        let rows: Vec<_> = (0..201).map(|id| r(id, 2)).collect();
        let mut out = [0; 205];
        assert_eq!(bridge(&rows, 200, None, &mut out), Some(200));
        assert_eq!(out[4], 257);
        assert_eq!(out[203], BRIDGE_UNREAD | 200);
        assert!(bridge(&rows, 0, None, &mut out).is_none());
    }

    #[test]
    fn invitations_admit_only_reviewed_contacts_and_bound_partial_failures() {
        let mut out = [0; 3];
        let contacts = [12, 31, 99];
        assert_eq!(invites(3, &contacts, &[99, 12], &mut out), Some(2));
        assert_eq!(&out[..2], &[0, 2]);
        assert_eq!(invites(3, &[], &[], &mut out), Some(0));
        assert!(invites(12, &contacts, &[], &mut out).is_none());
        assert!(invites(3, &[7, 7], &[], &mut out).is_none());
        assert!(invites(3, &contacts, &[99, 99], &mut out).is_none());
        assert!(invites(3, &contacts, &[49], &mut out).is_none());
    }

    #[test]
    fn legacy_unread_counts_do_not_reset_the_ordering_floor() {
        use InboxChange::*;
        assert_eq!(inbox(0, None, false, 1, None), CountOnly);
        assert_eq!(inbox(0, None, false, 0, Some(0)), WithMarker);
        assert_eq!(inbox(2, Some(100), true, 2, Some(100)), Ignore);
        assert_eq!(inbox(0, Some(100), true, 0, Some(101)), WithMarker);
        assert_eq!(inbox(2, Some(100), true, 2, None), CountOnly);
        assert_eq!(inbox(2, Some(100), false, 9, Some(99)), Ignore);
        assert_eq!(inbox(2, Some(100), false, 2, Some(100)), WithMarker);
        assert_eq!(inbox(2, Some(100), true, -1, Some(101)), Ignore);
    }

    #[test]
    fn session_roster_rejects_ambiguous_current_or_repeated_devices() {
        let mut order = [0; 4];
        let rows = [[-4, 3, 0], [0, 1, 1], [8, 4, 0], [i64::MAX, 4, 0]];
        assert_eq!(sessions(&rows, &mut order), Some(4));
        assert_eq!(order, [1, 2, 3, 0]);
        assert!(sessions(&rows[2..], &mut order).is_none());
        assert!(sessions(&[rows[1], rows[2], rows[2]], &mut order).is_none());
        assert!(sessions(&[rows[1], [1, 1, 1]], &mut order).is_none());
        assert!(sessions(&[rows[1], [0, 1, 0]], &mut order).is_none());
        assert!(sessions(&rows, &mut order[..3]).is_none());
    }

    #[test]
    fn first_unread_requires_exact_boundary_and_skips_outgoing_only() {
        let ids = [105, 104, 103, 101, 100];
        let flags = [0, 0, 1, 1, 0];
        assert_eq!(unread(100, &ids, &flags), Unread::Candidate(1));
        assert_eq!(unread(100, &ids, &[1; 5]), Unread::NoIncoming);
        assert_eq!(unread(99, &ids, &flags), Unread::Older);
        assert_eq!(unread(102, &ids, &flags), Unread::Missing);
        assert_eq!(unread(100, &[101, 101, 100], &[0; 3]), Unread::Invalid);
        assert_eq!(unread(100, &ids, &[0; 1]), Unread::Invalid);
        assert_eq!(unread(100, &ids, &[2; 5]), Unread::Invalid);
    }

    #[test]
    fn voice_levels_use_the_whole_envelope_in_little_endian_order() {
        let mut out = [255; WAVEFORM_BYTES];
        assert_eq!(waveform(&[], &mut out), Some(0));
        assert_eq!(waveform(&[8, 16, 24, 32], &mut out), Some(3));
        assert_eq!(&out[..3], &[65, 12, 2]);
        let mut input = [0; MAX_AMPLITUDES];
        input[1] = 255;
        input[255] = 255;
        assert_eq!(waveform(&input, &mut out), Some(63));
        assert_eq!(out[0], 31);
        assert_eq!(&out[61..], &[128, 15]);
        assert!(waveform(&input, &mut out[..62]).is_none());
        assert!(waveform(&[0; 257], &mut out).is_none());
    }

    #[test]
    fn protected_content_stays_in_the_builtin_viewer() {
        for flags in 0..=u8::MAX {
            let access = content_access(flags);
            if flags & (1 | 2 | 8) != 0 {
                assert_eq!(access & !8, 0);
                if flags & 128 == 0 {
                    assert_eq!(access, 0);
                }
            }
            if flags & (4 | 32 | 64) != 0 {
                assert_eq!(access, 0);
            }
            if flags & 16 != 0 {
                assert_eq!(access & (2 | 16), 0);
            }
        }
        assert_eq!(content_access(128 | 1), 8);
        assert_eq!(content_access(0), 31);
    }

    #[test]
    fn prefer_recoverable_idle_chats_and_keep_insertion_order_on_ties() {
        let rows = [[1, 0, 1], [2, 1, 2], [3, 8, 0], [4, 8, 0], [5, 11, 0]];
        assert_eq!(eviction(&rows), Some(2));
        assert_eq!(eviction(&rows[..2]), Some(1));
        assert_eq!(eviction(&[[1, i64::MAX, 0], [2, i64::MIN, 0]]), Some(1));
        assert_eq!(eviction(&[[1, 0, 4]]), None);
        assert_eq!(eviction(&[]), None);
        assert_eq!(eviction(&[[1, 0, 0]; MAX_CHATS + 1]), None);
    }

    #[test]
    fn schedule_action_separates_lookup_refresh_and_confirmation() {
        let row = [-(1_i64 << 38), (1_i64 << 43) + 1, 42, 52, 0, 0, 100, 135];
        let mut words = [0; 21];
        words[..8].copy_from_slice(&row);
        words[8..16].copy_from_slice(&row);
        for (action, target, required, can_cancel) in [(1, 200, 4, 0), (2, 0, 4, 0), (3, 0, 24, 1)]
        {
            words[16..].copy_from_slice(&[42, 80, action, target, can_cancel]);
            assert_eq!(schedule_action(&words), 1);
            words[20] |= 2;
            assert_eq!(schedule_action(&words), 0);
            words[20] |= required;
            assert_eq!(schedule_action(&words), 2);
            words[20] |= 32;
            assert_eq!(schedule_action(&words), 0);
            words[20] |= 64;
            assert_eq!(schedule_action(&words), 3);
            for index in 8..16 {
                let mut different = words;
                different[index] ^= 1;
                assert_eq!(schedule_action(&different), 0);
            }
            for index in [16, 17, 18, 19, 20] {
                let mut invalid = words;
                invalid[index] = i64::MAX;
                assert_eq!(schedule_action(&invalid), 0);
            }
            let mut formatted = words;
            formatted[15] = 7;
            assert_eq!(schedule_action(&formatted), if action == 1 { 3 } else { 0 });
        }
    }

    #[test]
    fn schedule_action_rechecks_expiry_bounds_and_delete_scope() {
        let row = [17, 2, 42, 52, 0, 0, 100, 135];
        let mut words = [0; 21];
        words[..8].copy_from_slice(&row);
        words[8..16].copy_from_slice(&row);
        words[16..].copy_from_slice(&[42, 80, 1, 80 + 365 * 86400, 102]);
        assert_eq!(schedule_action(&words), 3);
        for target in [0, 80, 100, 81 + 365 * 86400] {
            words[19] = target;
            assert_eq!(schedule_action(&words), 0);
        }
        words[18..].copy_from_slice(&[3, 0, 123]);
        assert_eq!(schedule_action(&words), 3);
        for missing in [1, 2, 8, 16, 32, 64] {
            words[20] = 123 ^ missing;
            assert_eq!(schedule_action(&words), 0);
        }
        words[20] = 123;
        words[17] = 100;
        assert_eq!(schedule_action(&words), 0);
    }

    #[test]
    fn only_independent_future_text_can_be_rescheduled() {
        let mut out = [0u32; 9];
        let rows = [
            [1, 0, 3],
            [2, 100, 7],
            [3, 80, 7],
            [4, 100, 15],
            [5, 100, 23],
            [6, 100, 39],
            [7, 100, 71],
            [8, 100, 6],
            [9, 100, 5],
        ];
        assert_eq!(schedule(&rows, 80, &mut out), Some(9));
        assert_eq!(out, [2, 65537, 3, 4, 5, 6, 7, 8, 0]);
        for invalid in [
            [1, 1, 7],
            [0, 1, 7],
            [2, 0, 7],
            [2, -1, 7],
            [2, 1, -1],
            [2, 1, 128],
        ] {
            assert_eq!(schedule(&[rows[0], invalid], 80, &mut out), None);
        }
        assert_eq!(schedule(&rows, 80, &mut out[..8]), None);
    }

    #[test]
    fn reviewed_group_requires_positive_evidence_for_each_destination() {
        for role in 0..=5 {
            for kind in 0..=4 {
                for evidence in 0..=1023 {
                    let ordinary = evidence & 60 == 60;
                    let accepted = (1..=4).contains(&role)
                        && evidence < 512
                        && match kind {
                            1 => evidence & 3 == 3,
                            2 => ordinary && (role < 3 || evidence & 64 != 0),
                            3 => ordinary && evidence & 384 == 384,
                            _ => false,
                        };
                    assert_eq!(reviewed_group(71, 71, kind, kind, role, evidence), accepted);
                }
            }
        }
        assert!(!reviewed_group(0, 0, 2, 2, 1, 511));
        assert!(!reviewed_group(-1, -1, 2, 2, 1, 511));
        assert!(!reviewed_group(7, 8, 2, 2, 1, 511));
        assert!(!reviewed_group(7, 7, 2, 3, 1, 511));
    }

    #[test]
    fn video_notes_need_their_own_permission() {
        for defaults in 0..=0x3ff {
            for personal in [0x1ff, 257, 21, 256, 1, 0] {
                let allowed = posting_v2(defaults, 2, personal, false, false);
                let note = (defaults & personal & 257) == 257;
                assert_eq!(allowed & 256 != 0, note);
                assert_eq!(
                    allowed as u8,
                    posting(defaults as u8, 2, personal as u8, false, false)
                );
            }
            assert_eq!(posting_v2(defaults, 3, 0, true, true), 0x3ff);
            assert_eq!(posting_v2(defaults, 3, 0, true, false), defaults & 128);
        }
        assert_eq!(posting_v2(1023, 2, 513, false, false), 513);
        assert_eq!(posting_v2(1024, 4, 0, true, true), 0);
        assert_eq!(posting_v2(1, 4, 1024, true, true), 0);
    }

    #[test]
    fn only_a_current_publisher_can_override_room_defaults() {
        for defaults in 0..=u8::MAX {
            assert_eq!(posting(defaults, 0, 255, false, true), 0);
            assert_eq!(posting(defaults, 4, 0, true, false), 255);
            assert_eq!(posting(defaults, 3, 0, true, true), 255);
            assert_eq!(posting(defaults, 3, 0, true, false), defaults & 128);
            assert_eq!(posting(defaults, 1, 255, true, true), defaults & 128);
            assert_eq!(
                posting(defaults, 2, 0b00010001, false, true) & !0b00010001,
                0
            );
            assert_eq!(
                posting(defaults, 2, 0b00010001, false, false) & !defaults,
                0
            );
            assert_eq!(posting(defaults, 2, 254, false, true), defaults & 128);
        }
        assert_eq!(posting(253, 2, 7, false, false), 5);
        assert_eq!(posting(255, 255, 255, false, true), 0);
    }

    #[test]
    fn spoiler_composer_counts_emoji_and_rejects_missing_or_split_sections() {
        let text: Vec<_> = "🌙\nRead\n🪶".encode_utf16().collect();
        let mut parts = [2, 4, 0, 2, 0];
        assert_eq!(spoiler_create(&text, &mut parts), Some(2));
        assert_eq!(parts[..4], [3, 4, 8, 2]);
        assert_eq!(spoiler_create(&text, &mut [0, 10, 0]), Some(1));
        for mut bad in [[2, 0, 5], [1, 4, 2], [2, 4, 3], [2, 4, 0], [0, u32::MAX, 0]] {
            assert_eq!(spoiler_create(&text, &mut bad), None);
        }
        for unit in [0, 32, 0x202e, 0xd800, 0xdc00] {
            assert_eq!(spoiler_create(&[unit], &mut [0, 1, 0]), None);
        }
        assert_eq!(spoiler_create(&[65; 4097], &mut [0, 4097, 0]), None);
    }

    #[test]
    fn spoiler_ranges_merge_in_utf16_and_reject_split_emoji() {
        let text: Vec<u16> = "a🪶b cdef".encode_utf16().collect();
        let mut spans = [[6, 2], [3, 1], [5, 2], [1, 2], [6, 1]];
        assert_eq!(spoilers(&text, &mut spans), Some(2));
        assert_eq!(&spans[..2], &[[1, 3], [5, 3]]);
        for invalid in [[1, 1], [2, 1], [3, 0], [8, 2], [u32::MAX, 1]] {
            assert_eq!(spoilers(&text, &mut [[5, 2], invalid]), None);
        }
        assert_eq!(spoilers(&text, &mut [[1, 2]; 257]), None);
    }

    #[test]
    fn file_hints_follow_duplicates_replacements_and_trim() {
        let mut files = FileWindows::default();
        let mut out = [0; 3];
        assert!(files.replace(10, &[4, 1, 4, 3]));
        assert!(files.change(-4, None, Some(4)));
        assert!(files.change(10, Some(4), Some(7)));
        assert_eq!(files.lookup(Some(4), &mut out), Some(2));
        assert_eq!(&out[..2], &[-4, 10]);
        assert_eq!(files.lookup(Some(4), &mut out[..1]), None);
        assert!(files.change(10, Some(4), None));
        assert_eq!(files.lookup(Some(4), &mut out), Some(1));
        assert_eq!(out[0], -4);
        assert!(files.change(-4, Some(4), None));
        assert_eq!(files.lookup(None, &mut out), Some(1));
        assert_eq!(out[0], 10);
        assert!(!files.change(10, Some(4), None));
        assert!(files.replace(10, &[38; HISTORY_WINDOW]));
        assert!(files.change(10, None, Some(56)));
        assert!(!files.change(10, None, Some(57)));
        assert!(files.change(10, Some(38), None));
        assert_eq!(files.lookup(Some(56), &mut out), Some(1));
        assert!(files.replace(10, &[]));
        assert_eq!(files.lookup(None, &mut out), Some(0));
    }

    #[test]
    fn file_hints_bound_loaded_windows_and_never_omit_a_collision() {
        let mut files = FileWindows::default();
        let mut out = [0; FILE_CHATS];
        for i in 0..FILE_CHATS {
            assert!(files.replace(i as i64, &[i as i64, -1]));
        }
        assert!(!files.replace(-1, &[1]));
        assert!(files.replace(10, &[1_i64 << 32 | 3]));
        assert_eq!(files.lookup(Some(3), &mut out), Some(2));
        assert_eq!(&out[..2], &[3, 10]);
        assert_eq!(files.lookup(Some(7000), &mut out), Some(0));
        assert_eq!(files.lookup(Some(-1), &mut out), Some(FILE_CHATS - 1));
    }

    #[test]
    fn context_never_substitutes_a_neighbor_for_a_missing_or_hidden_message() {
        let rows: [[i64; 3]; 31] = std::array::from_fn(|i| [-5, 50 - i as i64, 0]);
        assert_eq!(context(-5, 35, &rows), Some((0x7fff_ffff, 15)));
        assert_eq!(context(-5, 35, &rows[15..16]), Some((1, 0)));
        assert_eq!(context(-5, 34, &rows), None);
        assert_eq!(context(-5, 51, &rows), None);
        for bad in [
            [-6, 35, 0],
            [-5, 36, 0],
            [-5, 34, 0],
            [-5, 35, 1],
            [-5, 35, 8],
        ] {
            let mut changed = rows;
            changed[15] = bad;
            assert_eq!(context(-5, 35, &changed), None);
        }
        let mut hidden = rows;
        hidden[0][2] = 2;
        hidden[30][2] = 5;
        assert_eq!(context(-5, 35, &hidden), Some((0x3fff_fffe, 15)));
    }

    #[test]
    fn first_unread_context_validates_both_marker_and_incoming_message() {
        let mut rows = [
            [-5, 65, 1],
            [-5, 59, 0],
            [-5, 56, 0],
            [-5, 50, 8],
            [-5, 42, 0],
            [-5, 36, 0],
        ];
        assert_eq!(unread_context(-5, 42, &rows), Some((62, 2)));
        assert_eq!(unread_context(-5, 43, &rows), None);
        assert_eq!(unread_context(-5, 50, &rows), Some((62, 2)));
        assert_eq!(unread_context(-5, 42, &rows[3..]), None);
        assert_eq!(context(-5, 42, &rows), None);
        for bad in [1, 2, 4, 16, -1] {
            rows[2][2] = bad;
            assert_eq!(unread_context(-5, 42, &rows), None);
        }
        rows[2][2] = 0;
        rows[4][2] = 1;
        assert_eq!(unread_context(-5, 42, &rows), None);
    }

    #[test]
    fn failed_identity_stays_separate_from_retry_terms() {
        let row = [9, 4, 3, 10, 0, 7, 42, 100, 3];
        let mut identity = [0; 19];
        identity[..9].copy_from_slice(&row);
        identity[9..18].copy_from_slice(&row);
        identity[18] = 9;
        assert!(failed_row(&identity));
        let mut terms = [0; 21];
        terms[..19].copy_from_slice(&identity);
        assert!(!retry(&terms));
        terms[19] = 2;
        terms[20] = 1;
        assert!(!retry(&terms));
        for i in 0..identity.len() {
            let mut other = identity;
            other[i] += 1;
            assert!(!failed_row(&other));
        }
        for state in [0, 1, 2, 4, 5, 6, 7] {
            identity[8] = state;
            identity[17] = state;
            assert!(!failed_row(&identity));
        }
    }

    #[test]
    fn retry_binds_sender_reply_and_content_without_local_download_state() {
        let row = [9, 4, 3, 10, 0, 7, 42, 100, 3];
        let mut input = [0; 21];
        input[..9].copy_from_slice(&row);
        input[9..18].copy_from_slice(&row);
        input[18] = 9;
        input[20] = 1;
        assert!(retry(&input));
        for i in 0..input.len() {
            let mut other = input;
            other[i] += 1;
            assert!(!retry(&other));
        }
        for blocked in [0, 2, 3, 5, 9, 17, -1] {
            let mut other = input;
            other[20] = blocked;
            assert!(!retry(&other));
        }
        for mask in [1, 2, 4, 8, 16, 32, 64, 128, 256, 512] {
            let mut other = input;
            other[17] ^= mask;
            assert!(!retry(&other));
        }
        input[7] = 0;
        assert!(retry(&input)); // previously unknown file size
        input[2] = -3;
        input[11] = -3;
        assert!(!retry(&input));
        input[8] |= 256;
        input[17] |= 256;
        assert!(retry(&input));
        input[5] = 0;
        input[14] = 0;
        assert!(!retry(&input));
        input[18] = 0;
        assert!(retry(&input));
    }

    #[test]
    fn positions_replace_snapshots_and_apply_only_changed_membership() {
        let current = [[7, 90, 1], [0, 100, 1], [8, 3, 0]];
        let update = [[8, 3, 0], [7, 90, 0], [-1, i64::MAX, 1]];
        let mut out = [0; MAX_POSITIONS * 2];
        assert_eq!(positions(&current, &update, true, &mut out), Some(3));
        assert_eq!(&out[..3], &[1, 4, 5]);
        assert_eq!(positions(&current, &update[..1], false, &mut out), Some(0));
        assert_eq!(positions(&current, &[[7, 0, 1]], false, &mut out), Some(1));
        assert_eq!(out[0], 0);
        assert_eq!(positions(&current, &[], true, &mut out), Some(3));
        assert_eq!(&out[..3], &[0, 1, 2]);
        assert_eq!(positions(&current, &[], false, &mut out), None);
        assert_eq!(positions(&current, &update, false, &mut out), None);
        assert_eq!(positions(&current, &update, true, &mut out[..2]), None);
        assert_eq!(positions(&current, &[update[0]; 2], true, &mut out), None);
        for bad in [[-2, 1, 0], [1 << 31, 1, 0], [0, 2, 2]] {
            assert_eq!(positions(&current, &[bad], true, &mut out), None);
        }
        let full = std::array::from_fn::<_, MAX_POSITIONS, _>(|i| [i as i64, 1, 0]);
        assert_eq!(positions(&full, &[[-1, 1, 0]], false, &mut out), None);
        let other = full.map(|[id, _, _]| [id + 100, 2, 1]);
        assert_eq!(positions(&full, &other, true, &mut out), Some(out.len()));
        assert!(out.iter().enumerate().all(|(i, &p)| i == p as usize));
    }

    #[test]
    fn paused_drafts_require_a_direct_uninterrupted_resume_in_both_slots() {
        let row = [12, -400, 4, 91, 12, -400, 4, 91, 20_000, 3];
        assert!(draft_resume(&row));
        for i in 0..8 {
            let mut changed = row;
            changed[i] += 1;
            assert!(!draft_resume(&changed));
        }
        for flags in 0..128 {
            let mut changed = row;
            changed[9] = flags;
            assert_eq!(draft_resume(&changed), flags == 3);
        }
        for (kind, peer, valid) in [
            (0, 2, false),
            (1, 12, false),
            (1, 13, true),
            (2, 13, false),
            (2, 12, true),
            (3, 0, false),
            (5, 9, true),
            (6, 2, false),
        ] {
            assert_eq!(
                draft_resume(&[12, 1, kind, peer, 12, 1, kind, peer, 1, 3]),
                valid
            );
        }
        for size in [-1, 0, 20_001, i64::MAX] {
            let mut changed = row;
            changed[8] = size;
            assert!(!draft_resume(&changed));
        }
        assert!(!draft_resume(&[1, 0, 3, 2, 1, 0, 3, 2, 1, 3]));
        assert!(!draft_resume(&[1, i64::MIN, 3, 2, 1, i64::MIN, 3, 2, 1, 3]));
    }

    #[test]
    fn dialog_filters_keep_folder_order_and_distinguish_activity() {
        let flags = [1 | 8, 2 | 32, 3 | 64, 4 | 16, 5 | 128, 0, 1 | 32 | 64 | 128];
        let mut out = [0; MAX_CHATS];
        for (code, expected) in [
            (0, &[0, 1, 2, 3, 4, 5, 6][..]),
            (1, &[0, 1, 2, 3, 6]),
            (2, &[0, 3, 4, 6]),
            (3, &[1]),
            (4, &[2]),
            (5, &[4, 6]),
            (6, &[1, 6]),
            (7, &[2, 6]),
        ] {
            let count = dialog_filter(&flags, code, &mut out).unwrap();
            assert_eq!(&out[..count], expected);
        }
        assert_eq!(dialog_filter(&flags, 8, &mut out), None);
        assert_eq!(dialog_filter(&flags, 1, &mut out[..6]), None);
        assert_eq!(dialog_filter(&[7], 1, &mut out), None);
        assert_eq!(dialog_filter(&[8; MAX_CHATS], 1, &mut out), Some(MAX_CHATS));
        assert_eq!(out[MAX_CHATS - 1] as usize, MAX_CHATS - 1);
        assert_eq!(
            dialog_filter(&[8; MAX_CHATS + 1], 1, &mut [0; MAX_CHATS + 1]),
            None
        );
    }

    #[test]
    fn history_documents_require_two_save_grants_and_a_bounded_slot() {
        for kind in [10, 14] {
            let denied = [-3, 10, 5, 1_790_000_000, 0, kind, 42, DOCUMENT_BYTES];
            let mut row = denied;
            row[5] |= 16;
            assert!(history_media_v3(&row, &row));
            assert!(!history_media_v2(&row, &row));
            assert!(!history_media_v3(&denied, &denied));
            assert!(!history_media_v3(&row, &denied));
            assert!(!history_media_v3(&denied, &row));
            row[7] += 1;
            assert!(!history_media_v3(&row, &row));
        }
    }

    #[test]
    fn history_media_pins_every_numeric_field_and_rejects_unknown_file_sizes() {
        let row = [-5, 10, 3, 1790000000, 0, 1, 7, 20 * 1024 * 1024];
        assert!(history_media(&row, &row));
        for i in 0..row.len() {
            let mut changed = row;
            changed[i] += 1;
            assert!(!history_media(&row, &changed));
        }
        for (index, value) in [
            (0, 0),
            (1, 0),
            (2, 0),
            (3, -1),
            (4, 1),
            (5, 8),
            (6, 0),
            (7, 0),
            (7, 20 * 1024 * 1024 + 1),
        ] {
            let mut invalid = row;
            invalid[index] = value;
            assert!(!history_media(&invalid, &invalid));
        }
        let mut video = row;
        video[5] = 7;
        video[7] = 256 * 1024 * 1024;
        assert!(history_media(&video, &video));
        video[7] += 1;
        assert!(!history_media(&video, &video));
    }

    #[test]
    fn calendar_queries_respect_local_days_and_timestamp_limits() {
        let start = 1_790_000_000;
        for hours in [23, 24, 25] {
            let next = start + hours * 3600;
            assert_eq!(date_context(start, next, next, 0), next - 1);
            assert_eq!(date_context(start, next, next, start - 1), 0);
            assert_eq!(date_context(start, next, next, start), next - 1);
            assert_eq!(date_context(start, next, next, next), -1);
            assert_eq!(date_context(start, next, start + 35, 0), start + 35);
            assert_eq!(date_context(start, next, start + 35, start + 36), -1);
            assert_eq!(date_context(start, next, start - 1, 0), -1);
        }
        assert_eq!(date_context(i64::MAX, 1, i64::MAX, 0), -1);
        assert_eq!(date_context(start, start + 86_400, i64::MAX, 0), -1);
        assert_eq!(date_context(start, start + 1, start, 0), -1);
    }

    #[test]
    fn history_audio_rejects_mixed_kinds_and_oversized_downloads() {
        for (kind, mib) in [(8, 64), (12, 64), (9, 256), (13, 256)] {
            let mut row = [-5, 10, 3, 1790000000, 0, kind, 7, mib * 1024 * 1024];
            assert!(!history_media(&row, &row));
            assert!(history_media_v2(&row, &row));
            let mut changed = row;
            changed[5] ^= 1;
            assert!(!history_media_v2(&row, &changed));
            changed[5] = 10;
            assert!(!history_media_v2(&changed, &changed));
            row[7] += 1;
            assert!(!history_media_v2(&row, &row));
        }
    }

    #[test]
    fn recovery_needs_both_a_transient_failure_and_a_full_network_edge() {
        for events in [
            vec![1, 5, 3, 4],
            vec![2, 4, 5],
            vec![1, 3, 5, 4],
            vec![1, 3, 4, 5],
        ] {
            let run = |age| {
                events
                    .iter()
                    .fold(0, |state, &event| recovery(state, event, age))
            };
            assert_eq!(run(30_000), 6);
            assert_eq!(run(29_999), 4);
        }
        assert_eq!(recovery(4, 4, 30_000), 4);
        assert_eq!(recovery(3, 3, 30_000), 2);
        assert_eq!(recovery(0, 4, 30_000), 0);
        assert_eq!(recovery(5, 1, 30_000), 1);
        assert_eq!(recovery(6, 4, 30_000), 0);
        assert_eq!(recovery(5, 6, 30_000), 0);
    }

    #[test]
    fn poll_creation_is_bounded_after_text_filters_and_honors_the_server_limit() {
        fn pack(fields: &[&str]) -> Vec<u16> {
            let mut words = vec![];
            for field in fields {
                words.push(field.encode_utf16().count() as u16);
                words.extend(field.encode_utf16());
            }
            words
        }
        assert!(poll_create(&pack(&["🌙", "🌊", "🪶"]), 2));
        assert!(poll_create(
            &pack(&[&"🌙".repeat(255), &"🌊".repeat(100), "B"]),
            2
        ));
        assert!(!poll_create(&pack(&[&"🌙".repeat(256), "A", "B"]), 2));
        assert!(!poll_create(&pack(&["Q", &"🌙".repeat(101), "B"]), 2));
        assert!(!poll_create(&pack(&["Q", "A", "B", "C"]), 2));
        assert!(!poll_create(&pack(&["Q", "A"]), 10));
        assert!(!poll_create(&pack(&["Q", "A", "A"]), 10));
        assert!(!poll_create(&pack(&["Q", " ", "B"]), 10));
        assert!(!poll_create(&pack(&["Q", "A", "B\nC"]), 10));
        assert!(!poll_create(&[1, 81, 1, 65, 1, 0xd800], 10));
        assert!(!poll_create(&[1, 81, 1, 65, 1, 66, 2], 10));
    }
    #[test]
    fn voting_validates_option_order_visibility_and_prior_responses() {
        let options = [[2, 0], [0, 0], [1, 0]];
        assert_eq!(poll(&options, 127, 0, 50), Some(1));
        assert_eq!(poll(&options, 255, 51, 50), Some(3));
        assert_eq!(poll(&options, 255, 50, 50), Some(2));
        for bit in 0..7 {
            assert_eq!(poll(&options, 127 ^ (1 << bit), 0, 50), Some(0));
        }
        for state in 1..=7 {
            assert_eq!(poll(&[[0, state], [1, 0]], 127, 0, 50), Some(0));
        }
        for invalid in [[[0, 0], [0, 0]], [[0, 0], [2, 0]], [[1, 8], [0, 0]]] {
            assert_eq!(poll(&invalid, 255, 0, 50), None);
        }
        let max: [[u8; 2]; 64] = std::array::from_fn(|i| [i as u8, 0]);
        assert_eq!(poll(&max, 255, 0, 50), Some(3));
        assert_eq!(poll(&options, 255, -1, 50), None);
        assert_eq!(poll(&options, 255, 0, 0), None);
    }

    #[test]
    fn direct_receipts_ignore_regressions_and_local_ids() {
        assert_eq!(outbox(7, 8, 8, 7), (8, 2));
        assert_eq!(outbox(7, -1, 8, 7), (7, 1));
        assert_eq!(outbox(7, 6, 6, 7), (7, 2));
        assert_eq!(outbox(7, MAX_USER + 1, 8, 7), (7, 1));
        for flags in [0, 1, 2, 3, 4, 5, 6, 15, 23, 39, 255] {
            assert_eq!(outbox(7, 8, 1, flags), (8, 0));
        }
        for id in [-1, 0, MAX_USER + 1] {
            assert_eq!(outbox(7, 8, id, 7), (8, 0));
        }
    }

    #[test]
    fn album_checks_all_slots_and_never_admits_partial_results() {
        use Delivery::*;
        let input = [32, 12, 16, 0, 0, 0];
        assert_eq!(photo_album(&[input; 2], false), Pending);
        assert_eq!(photo_album(&[input; 10], false), Pending);
        assert_eq!(photo_album(&[input; 1], false), Invalid);
        assert_eq!(photo_album(&[input; 11], false), Invalid);
        assert_eq!(photo_album(&[input; 2], true), Invalid);
        let rows = [[32, 12, 16, 1, -7, 3], [32, 12, 16, 2, -7, 2]];
        assert_eq!(photo_album(&rows, true), Pending);
        for (i, n) in [
            (0, 0),
            (0, 10 * 1024 * 1024 + 1),
            (1, -1),
            (2, 10001),
            (3, 1),
            (4, 7),
            (4, 0),
            (5, 1),
            (5, 4),
        ] {
            let mut bad = rows;
            bad[1][i] = n;
            assert_eq!(photo_album(&bad, true), Invalid);
        }
        let mut complete = rows;
        complete[1][5] = 3;
        assert_eq!(photo_album(&complete, true), Sent);
    }

    #[test]
    fn delivery_reconciles_pending_and_early_updates() {
        use Delivery::*;
        let plan = |state, early| delivery(-2, -2, 12, true, state, early);
        assert_eq!(plan(1, 0), Pending);
        assert_eq!(plan(1, 1), Sent);
        assert_eq!(plan(1, 2), Failed);
        assert_eq!(plan(2, 1), Failed);
        assert_eq!(plan(0, 2), Failed);
        assert_eq!(plan(0, 0), Sent);
        assert_eq!(plan(3, 0), Invalid);
        assert_eq!(plan(0, 3), Invalid);
        assert_eq!(delivery(-2, 2, 12, true, 0, 1), Invalid);
        assert_eq!(delivery(0, 0, 12, true, 0, 1), Invalid);
        assert_eq!(delivery(2, 2, 0, true, 0, 1), Invalid);
        assert_eq!(delivery(2, 2, 12, false, 0, 1), Invalid);
    }

    #[test]
    fn message_updates_bind_chat_and_preserve_existing_final_rows() {
        let plan = |kind, state, context| message_update(kind, -8, -8, 41, 52, state, context);
        assert_eq!(plan(1, 1, 0), 9);
        assert_eq!(plan(1, 1, 3), 15);
        assert_eq!(plan(1, 1, 7), 7);
        assert_eq!(plan(1, 1, 4), 1);
        assert_eq!(plan(1, 1, 8), 0);
        assert_eq!(plan(1, 1, 19), 1);
        assert_eq!(plan(2, 3, 1), 3);
        assert_eq!(plan(2, 1, 2), 5);
        assert_eq!(plan(2, 1, 0), 1);
        assert_eq!(plan(2, 2, 3), 0);
        assert_eq!(plan(1, 3, 3), 0);
        assert_eq!(plan(1, 0, 0), 0);
        assert_eq!(plan(3, 1, 3), 0);
        assert_eq!(plan(1, 1, 32), 0);
        assert_eq!(message_update(0, -8, -8, 41, 0, 0, 0), 1);
        assert_eq!(message_update(0, -8, -8, 41, 0, 0, 16), 0);
        assert_eq!(message_update(0, -8, 8, 41, 0, 0, 0), 0);
        assert_eq!(message_update(1, -8, 8, 41, 52, 1, 0), 0);
        for bad in [0, -1, MAX_USER + 1, i64::MIN, i64::MAX] {
            assert_eq!(message_update(1, 8, 8, bad, 52, 1, 0), 0);
            assert_eq!(message_update(2, 8, 8, 41, bad, 3, 0), 0);
        }
    }

    #[test]
    fn deletions_cover_the_window_and_preserve_unseen_preview_boundaries() {
        let rows: Vec<_> = (1..=HISTORY_WINDOW as i64)
            .map(|id| if id % 2 == 0 { -id } else { id })
            .collect();
        let mut removed: Vec<_> = (1..=DELETION_BATCH as i64).rev().collect();
        let mut actions = [0; HISTORY_WINDOW];
        assert_eq!(
            deletions(&rows, &mut removed, -400, true, &mut actions),
            Some(3)
        );
        assert!(actions.chunks_exact(2).all(|pair| pair == [2, 1]));
        assert_eq!(
            deletions(&rows, &mut removed, 450, true, &mut actions),
            Some(2)
        );
        assert_eq!(
            deletions(&rows, &mut removed, -450, true, &mut actions),
            Some(1)
        );
        assert_eq!(
            deletions(&rows, &mut removed, 513, false, &mut actions),
            Some(0)
        );
        assert_eq!(actions, [1; HISTORY_WINDOW]);
        assert_eq!(
            deletions(
                &[i64::MIN, 0, MAX_USER + 1, 3],
                &mut [0, -3, 3, 3],
                i64::MIN,
                true,
                &mut actions
            ),
            Some(0)
        );
        assert_eq!(&actions[..4], &[0, 0, 0, 2]);
        assert_eq!(deletions(&[], &mut [4], 4, false, &mut []), Some(1));
        assert_eq!(deletions(&rows, &mut [], 0, false, &mut actions), None);
        assert_eq!(
            deletions(&rows, &mut [4], 4, false, &mut actions[..1]),
            None
        );
        removed.push(42);
        assert_eq!(deletions(&rows, &mut removed, 0, false, &mut actions), None);
    }

    #[test]
    fn only_listed_writeable_peers_are_forwarding_targets() {
        let keys = [0, 3, 10, 4, 5, 6, 8, 8, i64::MAX, i64::MIN];
        let mut out = [0; 10];
        let all = dialogs(&keys, None, &mut out).unwrap();
        assert_eq!(all.count, 10);
        assert!(all.ties);
        assert_eq!(out, [8, 2, 6, 7, 5, 4, 3, 1, 0, 9]);
        let flags = [9, 9, 10, 1, 2, 8, 25, 26, 41, 9];
        let filtered = dialogs(&keys, Some(&flags), &mut out).unwrap();
        assert_eq!(filtered.count, 2);
        assert!(!filtered.ties);
        assert_eq!(&out[..2], &[2, 1]);
        assert!(dialogs(&keys, Some(&flags[..2]), &mut out).is_none());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn page_cursor_does_not_count_hidden_or_repeated_peers() {
        let mut ids = vec![0, -1, MAX_USER + 1, 200, 8, 8];
        ids.extend(1..=25);
        let mut out = vec![0; ids.len()];
        assert_eq!(
            directory(200, 0, &ids, &mut out),
            Some(Selection {
                count: 24,
                more: true
            })
        );
        assert_eq!(out[0], 4);
        assert_eq!(ids[out[23] as usize], 24);
        assert_eq!(
            directory(200, 24, &ids, &mut out),
            Some(Selection {
                count: 1,
                more: false
            })
        );
        assert_eq!(ids[out[0] as usize], 25);
        assert!(directory(0, 0, &ids, &mut out).is_none());
        assert!(directory(200, 0, &ids, &mut []).is_none());
    }

    #[test]
    fn live_history_distinguishes_end_from_unusable_pages() {
        let mut out = [0; MAX_ROWS];
        let end = HistoryPage {
            window: Selection {
                count: 0,
                more: false,
            },
            valid: true,
        };
        assert_eq!(history_page(&[], 0, 1, false, &mut out), Some(end));
        let repeated = [8, 10, 8];
        assert_eq!(
            history_page(&repeated, 2, 2, false, &mut out)
                .unwrap()
                .window
                .count,
            0
        );
        assert!(history_page(&repeated, 2, 1, false, &mut out).is_none());
        assert!(history_page(&repeated, 3, 10, false, &mut out).is_none());
        assert!(history_page(&repeated, 4, 10, false, &mut out).is_none());
        assert!(history_page(&repeated, 0, 2, false, &mut out).is_none());
        assert!(history_page(&repeated, 2, 101, false, &mut out).is_none());
        assert!(history_page(&repeated, 2, 0, false, &mut out).is_none());
        assert!(history_page(&repeated, 2, 10, false, &mut out[..2]).is_none());
        assert!(history_page(&[8, 10], 2, 10, true, &mut out).is_none());
        for malformed in [[0, 8], [8, 8], [10, 8], [8, 0], [8, MAX_USER + 1]] {
            assert!(
                history_page(&[8, 10, malformed[0], malformed[1]], 2, 2, false, &mut out).is_none()
            );
        }
    }

    #[test]
    fn live_history_preserves_anchors_and_salvages_only_unseen_overlap() {
        let mut out = [0; MAX_ROWS];
        for (page, valid, refresh, positions) in [
            (&[8, 7, 5][..], true, false, &[4, 3, 0, 1][..]),
            (&[7, 5], true, false, &[3, 2, 0, 1]),
            (&[10, 8], true, true, &[3, 2]),
            (&[10, 10, 8], false, true, &[4, 3]),
            (&[0, 8, 4], false, false, &[4, 0, 1]),
            (&[8, 10, 9, 9, 0, 7], false, false, &[7, 0, 5, 1]),
            (&[7, 4, 5, 7], false, false, &[3, 4, 5, 0, 1]),
            (&[MAX_USER + 1, 7], false, true, &[3, 0, 1]),
        ] {
            let mut ids = vec![8, 10];
            ids.extend_from_slice(page);
            let plan = history_page(&ids, 2, 50, refresh, &mut out).unwrap();
            assert_eq!(plan.valid, valid, "{ids:?}");
            assert!(!plan.window.more);
            assert_eq!(&out[..plan.window.count], positions, "{ids:?}");
        }
    }

    #[test]
    fn inclusive_history_retains_the_nearest_predecessors_at_capacity() {
        let mut out = [0; MAX_ROWS];
        for cached in 1..=HISTORY_WINDOW {
            let mut ids = (100..100 + cached as i64).collect::<Vec<_>>();
            ids.extend((1..=100).rev());
            let plan = history_page(&ids, cached, 100, false, &mut out).unwrap();
            let keep = (HISTORY_WINDOW - cached).min(99);
            assert!(plan.valid);
            assert_eq!(plan.window.count, cached + keep);
            assert_eq!(plan.window.more, keep < 99);
            assert!(
                out[..plan.window.count]
                    .iter()
                    .map(|&i| ids[i as usize])
                    .eq(100 - keep as i64..100 + cached as i64)
            );
            assert_eq!(out[keep], 0);
        }
    }

    #[test]
    fn newest_revision_wins_before_the_retention_limit_is_applied() {
        let mut ids: Vec<_> = (1..=400).collect();
        ids.extend([75, 4, 75]);
        let mut out = [0; MAX_ROWS];
        assert_eq!(
            history(&ids, &mut out),
            Some(Selection {
                count: 400,
                more: false
            })
        );
        assert_eq!((out[3], out[74]), (401, 402));
        ids.extend([i64::MAX, 0, i64::MIN, 401]);
        assert_eq!(
            history(&ids, &mut out),
            Some(Selection {
                count: 400,
                more: true
            })
        );
        assert_eq!(
            (ids[out[0] as usize], ids[out[399] as usize]),
            (3, i64::MAX)
        );
        assert!(
            out[..400]
                .windows(2)
                .all(|pair| ids[pair[0] as usize] < ids[pair[1] as usize])
        );
        assert!(history(&[0; MAX_ROWS + 1], &mut out).is_none());
    }
}
