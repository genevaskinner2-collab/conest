//! Selection and literal filter policies for one TDLib login. Inputs are
//! borrowed per call. No message content or account data is retained.
use std::collections::BTreeSet;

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
    Some(Selection {
        count: unique - skip,
        more: skip != 0,
    })
}

pub const MAX_CHATS: usize = 3000;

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
                || !(0..=20 * 1024 * 1024).contains(&bytes)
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

/// Non-overlapping literal occurrences, linear even for repeated prefixes.
fn matches<'a>(text: &'a [u16], needle: &'a [u16]) -> impl Iterator<Item = usize> + 'a {
    let mut prefix = [0; MAX_PATTERN];
    let mut matched = 0;
    for i in 1..needle.len() {
        while matched > 0 && needle[i] != needle[matched] {
            matched = prefix[matched - 1];
        }
        if needle[matched] == needle[i] {
            matched += 1;
        }
        prefix[i] = matched;
    }
    matched = 0;
    text.iter().enumerate().filter_map(move |(i, &ch)| {
        while matched > 0 && ch != needle[matched] {
            matched = prefix[matched - 1];
        }
        if ch == needle[matched] {
            matched += 1;
        }
        if matched != needle.len() {
            return None;
        }
        matched = 0;
        Some(i + 1 - needle.len())
    })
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
        if matches(folded, word).next().is_some() {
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
        for at in matches(&lower, needle) {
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

#[cfg(test)]
mod dialog_tests {
    use super::*;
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
