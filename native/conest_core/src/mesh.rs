//! Opaque local carrier ownership. Account names, addresses and link keys
//! stay in the application. A result cannot open a session or authorize a peer.

pub const CAPACITY: u8 = 16;

/// One private route between explicitly consenting account devices.
/// The middle devices challenge the terminal independently before any
/// sealed request travels. No network identifiers enter this policy.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum PathAction {
    Refuse,
    Probe,
    Answer,
    Return,
    Ready,
    Carry,
    Admit,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct PrivatePath {
    /// Nibbles in origin to terminal order in the current signed list.
    pub members: u16,
    /// Local authority for this exact instance, independently of the wire.
    pub authorized: u16,
    pub local: u8,
    pub sender: u8,
    pub hops: u8,
    pub carrier: u8,
    pub phase: u8,
    pub state: u8,
    pub witnesses: u8,
    pub retained: u8,
}

impl PrivatePath {
    pub fn decide(self, elapsed_us: i64, size: i64) -> PathAction {
        use PathAction::*;
        // A direct holder continues to use the original one-hop request.
        if !(2..=3).contains(&self.hops)
            || self.carrier >= 3
            || !(0..120_000_000).contains(&elapsed_us)
            || !(1..=if self.phase == 2 { 96 * 1024 } else { 4096 }).contains(&size)
            || self.retained > 32
            || (self.state == 0 && self.retained == 32)
            || (self.state != 0 && self.retained == 0)
        {
            return Refuse;
        }
        let mut path = self.members;
        let mut seen = 0u16;
        let mut local = None;
        for i in 0..=self.hops {
            let slot = (path & 15) as u8;
            let bit = 1u16 << slot;
            if seen & bit != 0 || self.authorized & bit == 0 {
                return Refuse;
            }
            if slot == self.local {
                local = Some(i);
            }
            seen |= bit;
            path >>= 4;
        }
        let Some(at) = local else { return Refuse };
        if path != 0 || self.phase != self.state {
            return Refuse;
        }
        // Only the origin can inject a new probe or spend its own answer.
        // Each reply has to travel back over the same adjacent devices.
        let previous = match self.phase {
            0 | 2 => at.saturating_sub(1),
            1 if at < self.hops => at + 1,
            _ => return Refuse,
        };
        let expected = if self.phase == 0 {
            at.max(1)
        } else {
            self.hops + 1
        };
        if self.witnesses != expected
            || (self.members >> (4 * previous)) & 15 != u16::from(self.sender)
        {
            return Refuse;
        }
        match self.phase {
            0 if at == self.hops => Answer,
            0 => Probe,
            1 if at == 0 => Ready,
            1 => Return,
            2 if at == self.hops => Admit,
            2 => Carry,
            _ => Refuse,
        }
    }
}

/// One local physical resource, regardless of which protocol opens it.
/// A pending open counts as held until its connector and close complete.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum RadioAction {
    Refuse,
    Open,
    Wait,
    Release,
    Handoff,
    Quarantine,
}

pub const RADIO_WAITERS: u8 = 3;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct RadioSlot {
    pub resources: u8,
    pub waiting: u8,
    pub held: bool,
    pub uncertain: bool,
}

impl RadioSlot {
    pub fn decide(self, finished: bool, current: bool, confirmed: bool) -> RadioAction {
        use RadioAction::*;
        if self.resources > CAPACITY
            || self.waiting > RADIO_WAITERS
            || self.uncertain
            || (self.held && self.resources == 0)
            || (!self.held && self.waiting != 0)
        {
            return Refuse;
        }
        if finished {
            if !self.held || !current {
                return Refuse;
            }
            if !confirmed {
                return Quarantine;
            }
            return if self.waiting == 0 { Release } else { Handoff };
        }
        if current || confirmed {
            return Refuse;
        }
        if self.held && self.waiting < RADIO_WAITERS {
            Wait
        } else if !self.held && self.resources < CAPACITY {
            Open
        } else {
            Refuse
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum BudgetSlot {
    Reuse,
    Vacant,
    Retire(u8),
    Refuse,
}

/// Slots are in least-recently-used order for one network. In-flight server
/// results can still establish a wait, even after the last token refills.
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub struct BudgetUse {
    pub outstanding: u16,
    pub waiting: u16,
    pub spent: u16,
    pub throttled: u16,
}

impl BudgetUse {
    pub fn select(self, occupied: u8, same_owner: bool) -> Option<BudgetSlot> {
        let protected = self.outstanding | self.waiting | self.spent | self.throttled;
        if occupied > CAPACITY
            || (same_owner && occupied == 0)
            || (protected as u32 >> occupied) != 0
        {
            return None;
        }
        Some(if same_owner {
            BudgetSlot::Reuse
        } else if occupied < CAPACITY {
            BudgetSlot::Vacant
        } else if protected == u16::MAX {
            BudgetSlot::Refuse
        } else {
            BudgetSlot::Retire(protected.trailing_ones() as u8)
        })
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mode {
    Off,
    Merge,
    Relay,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Permission {
    pub current_link: bool,
    pub supported: bool,
    pub owner_present: bool,
    pub owner_matches: bool,
    pub keep_legacy: bool,
}

impl Permission {
    /// An explicit restriction wins over the inherited default, even when
    /// the provider has signed in to a different account in the same slot.
    pub fn resolve(self, choice: Option<Mode>) -> Mode {
        if !self.current_link || !self.supported || !self.owner_present {
            return Mode::Off;
        }
        match choice {
            Some(mode) if self.owner_matches => mode,
            None if self.keep_legacy => Mode::Merge,
            _ => Mode::Off,
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ForwardSide {
    Destination,
    Request,
    Reply,
}

/// A missing report leaves the normal pass-on delay in effect. Only a
/// current report can say that the sibling did not hear a particular peer.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ReachEvidence {
    Discard,
    Unheard,
    Heard(i64),
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct ReachReport {
    pub contacts_allowed: bool,
    pub current_link: bool,
    pub confirmed: bool,
    pub same_pairing: bool,
}

impl ReachReport {
    pub fn evidence(
        self,
        elapsed_us: i64,
        heard_seconds: Option<i64>,
        window_us: i64,
    ) -> ReachEvidence {
        if !self.contacts_allowed
            || !self.current_link
            || !self.confirmed
            || !self.same_pairing
            || window_us <= 0
            || !(0..=window_us).contains(&elapsed_us)
        {
            return ReachEvidence::Discard;
        }
        let Some(seconds) = heard_seconds else {
            return ReachEvidence::Unheard;
        };
        if !(0..=86_400).contains(&seconds) {
            return ReachEvidence::Discard;
        }
        let age = seconds * 1_000_000;
        if age > window_us - elapsed_us {
            ReachEvidence::Unheard
        } else {
            ReachEvidence::Heard(elapsed_us + age)
        }
    }
}

/// A holder may use a public hint for an unknown destination. A listed
/// device cannot fall back to ordinary contact consent when its local
/// membership row is missing or out of date.
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub struct ForwardPeer {
    pub known: bool,
    pub active: bool,
    pub sibling: bool,
    pub listed: bool,
    pub revoked: bool,
    pub removed: bool,
    pub current_link: bool,
    pub local_confirmed: bool,
    pub sharing: bool,
    pub consent: bool,
}

impl ForwardPeer {
    pub fn allows(self, side: ForwardSide) -> bool {
        if self.revoked || self.sibling != self.listed {
            return false;
        }
        let destination = side == ForwardSide::Destination;
        if !self.known {
            return destination && !self.removed && !self.listed;
        }
        if !self.active {
            return false;
        }
        if !self.sibling {
            return destination || self.consent;
        }
        self.current_link
            && (destination
                || (self.local_confirmed
                    && self.sharing
                    && (side == ForwardSide::Request || self.consent)))
    }
}

/// Previously accepted work that can survive turning off one carrier.
/// Bits 0..2 are XMPP, Matrix and email. Bit 3 is an explicitly bound
/// non-carrier request. A relink or full withdrawal keeps no old rights.
pub fn retained_grants(
    enabled: u8,
    disabled: u8,
    legacy: bool,
    same_link: bool,
    withdrawn: u8,
) -> Option<u8> {
    if !matches!(withdrawn, 1 | 2 | 4) || (enabled | disabled) > 7 || enabled & disabled != 0 {
        return None;
    }
    if !same_link {
        return Some(0);
    }
    let prior = if legacy { 0b1111 & !disabled } else { enabled };
    Some(prior & !withdrawn)
}

/// Only changes to a login or its binding retire a live carrier. XMPP
/// endpoints are reconnect hints. A mail host or Matrix homeserver is a
/// principal of the actual session. A cursor update never ends a session.
/// Bit 0 = XMPP, bit 1 = Matrix, bit 2 = mail.
#[derive(Clone, Copy, Default, PartialEq, Eq, Debug)]
pub struct BindingDelta {
    pub presence: u8,
    pub principal: u8,
    pub device: u8,
    pub login: u8,
    pub server: u8,
    pub cursor: u8,
}

impl BindingDelta {
    pub fn retire(self) -> Option<u8> {
        let local = self.presence | self.principal | self.device | self.login;
        if local | self.server | self.cursor > 7 {
            return None;
        }
        Some(local | (self.server & 0b110))
    }
}

/// The original four-slot interface continues to reject unknown bits.
pub fn local_bindings(
    presence: u8,
    principal: u8,
    endpoint: u8,
    network: u8,
    preferences: u8,
    cursor: u8,
) -> Option<(u8, u8)> {
    if (presence | principal | network) > 15 {
        return None;
    }
    local_sessions(presence, principal, endpoint, network, preferences, cursor)
}

/// Bits identify MeshCore, Meshtastic, Reticulum, Nostr, Bluetooth and Tor.
/// A changed identity or route requires a fresh session. Only the two radio
/// chat preferences can change in place. A Nostr cursor is progress only.
pub fn local_sessions(
    presence: u8,
    principal: u8,
    endpoint: u8,
    network: u8,
    preferences: u8,
    cursor: u8,
) -> Option<(u8, u8)> {
    if presence | principal | endpoint > 63 {
        return None;
    }
    carrier_sessions(presence, principal, endpoint, network, preferences, cursor)
}

/// Telegram and Discord occupy bits six and seven. A changed bot login
/// or destination retires just that bot, independently of the radio bits.
pub fn carrier_sessions(
    presence: u8,
    principal: u8,
    endpoint: u8,
    network: u8,
    preferences: u8,
    cursor: u8,
) -> Option<(u8, u8)> {
    if endpoint & !0b1100_0111 != 0
        || network & !0b0010_1100 != 0
        || preferences & !0b0000_0011 != 0
        || cursor & !0b0000_1000 != 0
    {
        return None;
    }
    let retire = presence | principal | endpoint | network;
    Some((retire, preferences & !retire))
}

/// An attached carrier is checked on every authorized handoff, including
/// the interval between a vault edit and the old adapter being detached.
/// The Matrix client can rotate its own login while the SDK device stays
/// live. Its caller must independently own the same SDK session incarnation.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct SessionBinding {
    pub principal_matches: bool,
    pub device_matches: bool,
    pub login_matches: bool,
    pub server_matches: bool,
    pub sdk_owned: bool,
}

impl SessionBinding {
    pub fn current(self, carrier: u8) -> Option<bool> {
        if !matches!(carrier, 1 | 2 | 4) || (self.sdk_owned && carrier != 2) {
            return None;
        }
        let changed = |same| if same { 0 } else { carrier };
        let delta = BindingDelta {
            principal: changed(self.principal_matches),
            device: changed(self.device_matches),
            login: changed(self.login_matches || self.sdk_owned),
            server: changed(self.server_matches),
            ..Default::default()
        };
        Some(delta.retire()? == 0)
    }
}

/// All time values are relative microseconds. The caller owns the queue,
/// its clock and the rolling quota ledger. Projection never spends a turn.
#[derive(Clone, Copy, Debug, Default)]
pub struct Turn {
    pub gap: i64,
    pub elapsed: i64,
    pub tokens: f64,
    pub rest: i64,
    pub quota_wait: i64,
    pub window: i64,
    pub windows: i64,
    pub ahead: i64,
}

impl Turn {
    pub fn wait(self) -> Option<i64> {
        self.wait_with_burst(1)
    }

    /// The queue may already fit in a refilled bucket. Count only the
    /// uncovered frames and retain fractional credit through the next gap.
    /// The old ABI has no capacity argument and remains single-token.
    pub fn wait_with_burst(self, burst: i64) -> Option<i64> {
        if !(1..=i64::from(u32::MAX)).contains(&burst)
            || self.gap < 0
            || self.rest < 0
            || self.quota_wait < 0
            || self.window < 0
            || self.windows < 0
            || self.ahead < 0
            || !self.tokens.is_finite()
            || self.tokens < 0.0
        {
            return None;
        }
        let mut ahead = self.ahead;
        let mut partial = 0;
        let first = if self.rest > 0 {
            // A named server wait drains the burst and pauses refills.
            self.rest.saturating_add(self.gap)
        } else if self.gap > 0 {
            let available =
                (self.tokens + self.elapsed.max(0) as f64 / self.gap as f64).min(burst as f64);
            if available > 1.0 && ahead > 0 {
                let whole = available as i64;
                if whole > ahead {
                    ahead = 0;
                } else {
                    ahead -= whole;
                    partial = ((1.0 - available.fract()) * self.gap as f64).ceil() as i64;
                }
            }
            ((1.0 - available).max(0.0) * self.gap as f64).ceil() as i64
        } else {
            0
        };
        // Quota and pacing run concurrently. A batch that spans more
        // windows also needs sufficient spacing for all intervening turns.
        Some(
            first
                .max(self.quota_wait)
                .saturating_add(self.window.saturating_mul(self.windows))
                .saturating_add(partial)
                .saturating_add(self.gap.saturating_mul(ahead)),
        )
    }
}

const ENVELOPE_LIMIT: i64 = 64 * 1024;

/// One sealed frame as it will actually leave the holder. A sparse legacy
/// request can grow during conversion, and a request carrying unknown fields
/// can shrink. Both sizes count against the same limit. A restored request
/// has no original encoding and must never be charged a second time.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct ForwardFrame {
    pub sealed: bool,
    pub supported: bool,
    pub addressed: bool,
    pub recipient_matches: bool,
    pub to_sender: bool,
    pub from_sender: bool,
    pub return_endpoint: bool,
    pub hints_empty: bool,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum ForwardAdmission {
    Request(i64),
    Reply(i64),
}

impl ForwardFrame {
    pub fn admit(self, wire: i64, received: i64) -> Option<ForwardAdmission> {
        if !self.sealed
            || !self.supported
            || !self.addressed
            || !self.recipient_matches
            || self.to_sender
            || !(1..=ENVELOPE_LIMIT).contains(&wire)
            || !(0..=ENVELOPE_LIMIT).contains(&received)
        {
            return None;
        }
        // A sender ID resembling a return endpoint is still a request.
        // A reply never borrows a requester-supplied route or debit.
        if self.from_sender {
            return Some(ForwardAdmission::Request(wire.max(received)));
        }
        (self.return_endpoint && self.hints_empty && received == 0)
            .then_some(ForwardAdmission::Reply(wire))
    }
}

/// One admission for a sealed forwarding request. A retry of an already
/// queued envelope does not enter this command. No sender address crosses
/// the boundary. The owner persists the accepted usage with the envelope.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct ForwardUsage {
    pub count: u32,
    pub bytes: u32,
    pub rollover: bool,
}

impl ForwardUsage {
    pub fn reserve(
        prior_day: i64,
        day: i64,
        count: i64,
        bytes: i64,
        size: i64,
        sender_pending: i64,
        total_pending: i64,
    ) -> Option<Self> {
        if !(0..=100_000_000).contains(&day)
            || !(0..=day).contains(&prior_day)
            || !(0..=500).contains(&count)
            || !(count..=8 * 1024 * 1024).contains(&bytes)
            || bytes > count * ENVELOPE_LIMIT
            || !(1..=ENVELOPE_LIMIT).contains(&size)
            || !(0..500).contains(&total_pending)
            || !(0..50).contains(&sender_pending)
            || sender_pending > total_pending
        {
            return None;
        }
        let rollover = day != prior_day;
        let next_count = if rollover { 1 } else { count + 1 };
        let next_bytes = if rollover { size } else { bytes + size };
        if next_count > 500 || next_bytes > 8 * 1024 * 1024 {
            return None;
        }
        Some(Self {
            count: next_count as u32,
            bytes: next_bytes as u32,
            rollover,
        })
    }
}

/// One monotonic clock per profile. Phase is sampled from UTC only at
/// the first frame, so correcting the wall clock cannot renew a budget.
/// A stopped or reset timer cannot move the accepted window backwards.
pub fn ingress_window(
    origin: i64,
    tick: i64,
    phase: i64,
    prior: i64,
    total: i64,
    endpoint: i64,
) -> Option<i64> {
    const MINUTE: i64 = 60_000_000;
    if origin < 0
        || tick < origin
        || !(0..MINUTE).contains(&phase)
        || prior < 0
        || !(0..=600).contains(&total)
        || !(0..=60).contains(&endpoint)
        || endpoint > total
    {
        return None;
    }
    let elapsed = tick - origin;
    let window = elapsed / MINUTE + (elapsed % MINUTE + phase) / MINUTE;
    (window > prior || (window == prior && total < 600 && endpoint < 60)).then_some(window)
}

/// Gateways are ordered lexically by the caller. Only local score bits,
/// round-trip estimates and target-specific tie breaks enter this command.
/// An incumbent yields only to better reach or a reachable direct path.
#[derive(Clone, Copy, Default, Debug)]
pub struct Gateway {
    pub flags: u8,
    pub rtt: f64,
    pub tie: u32,
}

impl Gateway {
    const REACH: u8 = 1;
    const DIRECT: u8 = 2;
    const MAINS: u8 = 4;
    const DESKTOP: u8 = 8;
    const METERED: u8 = 16;

    pub fn rank(scores: &[Self], current: Option<usize>) -> Option<(Vec<usize>, usize)> {
        if scores.is_empty()
            || scores.len() > usize::from(CAPACITY)
            || current.is_some_and(|id| id >= scores.len())
            || scores.iter().any(|score| score.flags > 31)
        {
            return None;
        }
        let mut order: Vec<_> = (0..scores.len()).collect();
        let has = |id: usize, bit| scores[id].flags & bit != 0;
        order.sort_unstable_by(|&a, &b| {
            let prefer = |bit| has(b, bit).cmp(&has(a, bit));
            let x = scores[a];
            let y = scores[b];
            // Dart's double.compareTo puts all NaNs last and distinguishes
            // negative and positive zero.
            let rtt = |v: f64| if v.is_nan() { f64::NAN } else { v };
            prefer(Self::REACH)
                .then_with(|| prefer(Self::DIRECT))
                .then_with(|| rtt(x.rtt).total_cmp(&rtt(y.rtt)))
                .then_with(|| prefer(Self::MAINS))
                .then_with(|| prefer(Self::DESKTOP))
                .then_with(|| prefer(Self::METERED).reverse())
                .then_with(|| x.tie.cmp(&y.tie))
                .then_with(|| a.cmp(&b))
        });
        let first = order[0];
        let keep = current.filter(|&old| {
            !has(first, Self::REACH)
                || (has(old, Self::REACH) && (!has(first, Self::DIRECT) || has(old, Self::DIRECT)))
        });
        Some((order, keep.unwrap_or(first)))
    }
}

/// A MeshCore radio carries base64. Shortening a chunk by three bytes
/// saves one quartet. Within a group of three, retain as many full-size
/// chunks as possible. Every chunk and the frame count must still fit a
/// receiver using the original framing limits.
pub fn radio_layout(
    length: i64,
    limit: i64,
    chunk: i64,
    full: i64,
    short: i64,
    quota: i64,
) -> Option<(u8, u8)> {
    if !(1..=i64::from(u32::MAX)).contains(&limit)
        || !(1..=limit).contains(&chunk)
        || !(1..=limit).contains(&length)
        || !(1..=i64::from(u32::MAX)).contains(&full)
        || !(1..=i64::from(u32::MAX)).contains(&short)
        || quota < 1
    {
        return None;
    }
    let frames = (length - 1) / chunk + 1;
    let original = (u8::try_from(frames).ok()?, 3);
    if chunk <= 3 || frames <= 3 || full <= short || 3 * full <= quota {
        return Some(original);
    }
    let leading = if 2 * full + short <= quota {
        2
    } else if full + 2 * short <= quota {
        1
    } else {
        return Some(original);
    };
    let stride = chunk * 3 - (3 - leading) * 3;
    let groups = (length - 1) / stride;
    let remaining = length - groups * stride;
    let count = groups * 3
        + if remaining <= chunk {
            1
        } else if remaining <= 2 * chunk - if leading == 1 { 3 } else { 0 } {
            2
        } else {
            3
        };
    if count > 255 || count > (limit - 1) / chunk + 1 {
        return Some(original);
    }
    Some((count as u8, leading as u8))
}

/// Relative release times for a single account's rolling frame quota.
/// The ring has one entry per quota unit, with free entries first. Pacing
/// continues while older sends expire. A new send reuses the earliest
/// entry and can only release it at the end of its own window.
pub const MAX_PROJECTION: usize = 4096;

/// Change a running account's quota window without granting a fresh burst.
/// The application retains the clock, named waits and the original rows.
/// Ages are relative microseconds, oldest first. One row spends one turn.
#[derive(Clone, Copy, Debug)]
pub struct QuotaChange {
    pub gap: i64,
    pub burst: i64,
    pub quota: i64,
    pub window: i64,
    pub tokens: f64,
}

impl QuotaChange {
    /// Return the newest quota units to retain and the available credit.
    /// Each suffix of recent sends bounds the remaining burst. This avoids
    /// giving back prior sends when switching repeatedly between policies.
    pub fn carry(self, rows: &[[i64; 2]]) -> Option<(i64, f64)> {
        if rows.len() > MAX_PROJECTION
            || self.gap <= 0
            || !(1..=MAX_PROJECTION as i64).contains(&self.burst)
            || !(1..=MAX_PROJECTION as i64).contains(&self.quota)
            || self.window <= 0
            || !self.tokens.is_finite()
            || self.tokens < 0.0
        {
            return None;
        }
        let mut credit = self.tokens.min(self.burst as f64);
        let mut spent = 0;
        let mut previous = 0;
        for (index, &[age, cost]) in rows.iter().rev().enumerate() {
            if age < previous || !(1..=MAX_PROJECTION as i64).contains(&cost) {
                return None;
            }
            previous = age;
            if age < self.window {
                spent = self.quota.min(spent + cost);
            }
            let remaining = self.burst - (index as i64 + 1);
            credit = credit.min(remaining as f64 + age as f64 / self.gap as f64);
        }
        Some((spent, credit.max(0.0)))
    }
}

#[derive(Clone, Copy, Debug)]
pub struct FrameWindow {
    pub gap: i64,
    pub elapsed: i64,
    pub tokens: f64,
    pub rest: i64,
    pub window: i64,
    pub burst: i64,
}

struct Pacer {
    gap: f64,
    capacity: f64,
    credit: f64,
    at: i64,
}

impl Pacer {
    // A turn replenishes credit while waiting for either a free slot or
    // the radio's inter-frame pause. A named rest pauses refills.
    fn issue(&mut self, earliest: i64) -> i64 {
        let ready = ((1.0 - self.credit).max(0.0) * self.gap).ceil() as i64;
        let issued = earliest.max(self.at.saturating_add(ready));
        if self.gap > 0.0 {
            self.credit = ((self.credit + (issued - self.at) as f64 / self.gap).min(self.capacity)
                - 1.0)
                .max(0.0);
        }
        self.at = issued;
        issued
    }
}

impl FrameWindow {
    fn pacer(self) -> Option<Pacer> {
        if !(1..=i64::from(u32::MAX)).contains(&self.burst)
            || self.gap < 0
            || self.rest < 0
            || self.window < 0
            || self.tokens < 0.0
            || !self.tokens.is_finite()
        {
            return None;
        }
        let gap = self.gap as f64;
        let capacity = self.burst as f64;
        let credit = if self.rest == 0 && self.gap > 0 {
            (self.tokens + self.elapsed.max(0) as f64 / gap).min(capacity)
        } else {
            0.0
        };
        Some(Pacer {
            gap,
            capacity,
            credit,
            at: self.rest,
        })
    }

    pub fn wait(self, releases: &mut [i64], frames: usize) -> Option<i64> {
        let mut pacer = self.pacer()?;
        if !(1..=MAX_PROJECTION).contains(&releases.len())
            || !(1..=MAX_PROJECTION).contains(&frames)
            || releases[0] < 0
            || releases[releases.len() - 1] > self.window
            || !releases.is_sorted()
        {
            return None;
        }
        for frame in 0..frames {
            let slot = &mut releases[frame % releases.len()];
            *slot = pacer.issue(*slot).saturating_add(self.window);
        }
        Some(pacer.at)
    }

    /// The first `spent` rows are [remaining time, bytes] in expiry order.
    /// Following rows are [pause since previous frame, bytes] in send order.
    /// Replace each pause with its expiry to reuse the scratch buffer as a
    /// FIFO. Each row retires at most once, independent of the byte quota.
    pub fn byte_wait(self, quota: i64, rows: &mut [[i64; 2]], spent: usize) -> Option<i64> {
        let mut pacer = self.pacer()?;
        if quota < 1
            || spent > MAX_PROJECTION
            || !(1..=MAX_PROJECTION).contains(&rows.len().checked_sub(spent)?)
        {
            return None;
        }
        let mut used = 0;
        let mut previous = 0;
        for (index, &[delay, cost]) in rows.iter().enumerate() {
            if delay < 0 || !(1..=quota).contains(&cost) {
                return None;
            }
            if index < spent {
                if delay < previous || delay > self.window || used > quota - cost {
                    return None;
                }
                previous = delay;
                used += cost;
            } else if index == spent && delay != 0 {
                return None;
            }
        }
        let mut head = 0;
        for index in spent..rows.len() {
            let [pause, cost] = rows[index];
            let mut earliest = pacer.at.saturating_add(pause);
            while used > quota - cost {
                earliest = earliest.max(rows[head][0]);
                used -= rows[head][1];
                head += 1;
            }
            rows[index][0] = pacer.issue(earliest).saturating_add(self.window);
            used += cost;
        }
        Some(pacer.at)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn private_path_asks_each_device_and_consumes_one_reverse_answer() {
        use PathAction::*;
        for hops in [2u8, 3] {
            for position in 0..=hops {
                let path = PrivatePath {
                    members: if hops == 2 { 0x210 } else { 0x3210 },
                    authorized: 0b1111,
                    local: position,
                    sender: position.saturating_sub(1),
                    hops,
                    carrier: 0,
                    phase: 0,
                    state: 0,
                    witnesses: position.max(1),
                    retained: 0,
                };
                assert_eq!(
                    path.decide(0, 4096),
                    if position == hops { Answer } else { Probe }
                );
                let reply = PrivatePath {
                    sender: position + 1,
                    witnesses: hops + 1,
                    phase: 1,
                    state: 1,
                    retained: 32,
                    ..path
                };
                assert_eq!(
                    reply.decide(119_999_999, 4096),
                    if position == hops {
                        Refuse
                    } else if position == 0 {
                        Ready
                    } else {
                        Return
                    }
                );
                let carry = PrivatePath {
                    phase: 2,
                    state: 2,
                    sender: path.sender,
                    ..reply
                };
                assert_eq!(
                    carry.decide(10, 96 * 1024),
                    if position == hops { Admit } else { Carry }
                );
                for step in [path, reply, carry] {
                    for missing in 0..=hops {
                        assert_eq!(
                            PrivatePath {
                                authorized: 15 ^ (1 << missing),
                                ..step
                            }
                            .decide(0, 1),
                            Refuse
                        );
                    }
                    for bad in [
                        PrivatePath {
                            members: step.members & !0xf0,
                            ..step
                        },
                        PrivatePath { sender: 15, ..step },
                        PrivatePath { local: 15, ..step },
                        PrivatePath { carrier: 3, ..step },
                        PrivatePath { state: 3, ..step },
                        PrivatePath {
                            witnesses: 0,
                            ..step
                        },
                        PrivatePath {
                            retained: 33,
                            ..step
                        },
                    ] {
                        assert_eq!(bad.decide(0, 1), Refuse);
                    }
                    for (age, size) in [(-1, 1), (120_000_000, 1), (0, 0), (0, 96 * 1024 + 1)] {
                        assert_eq!(step.decide(age, size), Refuse);
                    }
                }
            }
        }
    }

    #[test]
    fn radio_handoff_needs_the_current_owner_and_a_confirmed_close() {
        use RadioAction::*;
        for resources in 0..=CAPACITY + 1 {
            for waiting in 0..=RADIO_WAITERS + 1 {
                let slot = RadioSlot {
                    resources,
                    waiting,
                    held: true,
                    uncertain: false,
                };
                let valid = (1..=CAPACITY).contains(&resources) && waiting <= RADIO_WAITERS;
                let expected = if !valid {
                    Refuse
                } else if waiting == 0 {
                    Release
                } else {
                    Handoff
                };
                assert_eq!(slot.decide(true, true, true), expected);
                assert_eq!(slot.decide(true, false, true), Refuse);
                assert_eq!(
                    slot.decide(true, true, false),
                    if valid { Quarantine } else { Refuse }
                );
                assert_eq!(
                    slot.decide(false, false, false),
                    if valid && waiting < RADIO_WAITERS {
                        Wait
                    } else {
                        Refuse
                    }
                );
                let blocked = RadioSlot {
                    uncertain: true,
                    ..slot
                };
                assert_eq!(blocked.decide(false, false, false), Refuse);
                assert_eq!(blocked.decide(true, true, true), Refuse);
                let vacant = RadioSlot {
                    held: false,
                    ..slot
                };
                assert_eq!(
                    vacant.decide(false, false, false),
                    if waiting == 0 && resources < CAPACITY {
                        Open
                    } else {
                        Refuse
                    }
                );
            }
        }
    }

    #[test]
    fn only_a_current_report_can_expedite_or_prefer_a_sibling() {
        use ReachEvidence::{Discard, Heard, Unheard};
        let active = ReachReport {
            contacts_allowed: true,
            current_link: true,
            confirmed: true,
            same_pairing: true,
        };
        let window = 900_000_000;
        assert_eq!(active.evidence(0, None, window), Unheard);
        assert_eq!(active.evidence(0, Some(0), window), Heard(0));
        assert_eq!(active.evidence(1_000_000, Some(899), window), Heard(window));
        assert_eq!(active.evidence(1_000_001, Some(899), window), Unheard);
        assert_eq!(active.evidence(window + 1, None, window), Discard);
        assert_eq!(active.evidence(-1, Some(0), window), Discard);
        assert_eq!(active.evidence(0, Some(-1), window), Discard);
        assert_eq!(active.evidence(0, Some(86_401), window), Discard);
        assert_eq!(active.evidence(0, None, 0), Discard);
        assert_eq!(active.evidence(i64::MAX, Some(1), i64::MAX), Unheard);
        let retired = ReachReport {
            current_link: false,
            ..active
        };
        assert_eq!(retired.evidence(0, None, window), Discard);
    }

    #[test]
    fn quota_changes_keep_latest_debits_and_cannot_mint_tokens() {
        let change = QuotaChange {
            gap: 20,
            burst: 3,
            quota: 4,
            window: 100,
            tokens: 10.0,
        };
        assert_eq!(change.carry(&[]), Some((0, 3.0)));
        assert_eq!(change.carry(&[[100, 4], [99, 2]]), Some((2, 3.0)));
        assert_eq!(change.carry(&[[50, 3], [10, 2], [0, 1]]), Some((4, 1.5)));
        assert_eq!(change.carry(&[[5, 1]; 4]), Some((4, 0.0)));
        let blocked = QuotaChange {
            tokens: 0.0,
            ..change
        };
        assert_eq!(blocked.carry(&[]), Some((0, 0.0)));
        for rows in [&[[1, 1], [2, 1]], &[[1, 1], [-1, 1]], &[[1, 0], [1, 1]]] {
            assert_eq!(change.carry(rows), None);
        }
        assert_eq!(change.carry(&[[0, 1]; MAX_PROJECTION + 1]), None);
    }

    #[test]
    fn bot_owners_and_destinations_retire_only_the_changed_sessions() {
        let sessions = carrier_sessions;
        assert_eq!(sessions(0, 64, 128, 0, 3, 8), Some((192, 3)));
        assert_eq!(sessions(128, 16, 1, 32, 3, 8), Some((177, 2)));
        assert_eq!(sessions(0, 128, 64, 8, 3, 8), Some((200, 3)));
        assert_eq!(sessions(0, 0, 8, 0, 3, 8), None);
        assert_eq!(sessions(0, 0, 0, 64, 3, 8), None);
        assert_eq!(sessions(0, 0, 0, 0, 128, 8), None);
        assert_eq!(sessions(0, 0, 0, 0, 3, 64), None);
        assert_eq!(local_sessions(0, 0, 64, 0, 3, 8), None);
        assert_eq!(local_bindings(0, 0, 128, 0, 3, 8), None);
    }

    #[test]
    fn local_sessions_separate_bluetooth_and_tor_from_radios() {
        let sessions = local_sessions;
        assert_eq!(sessions(16, 0, 0, 32, 3, 8), Some((48, 3)));
        assert_eq!(sessions(2, 16, 0, 0, 3, 8), Some((18, 1)));
        assert_eq!(sessions(0, 32, 0, 0, 3, 8), Some((32, 3)));
        assert_eq!(sessions(64, 0, 0, 0, 0, 0), None);
        assert_eq!(sessions(0, 0, 0, 16, 0, 0), None);
        assert_eq!(local_bindings(0, 0, 0, 32, 0, 0), None);
    }

    #[test]
    fn local_settings_apply_only_on_retained_radios() {
        let bindings = local_bindings;
        assert_eq!(bindings(0, 0, 0, 0, 3, 8), Some((0, 3)));
        assert_eq!(bindings(0, 1, 0, 8, 3, 8), Some((9, 2)));
        assert_eq!(bindings(4, 0, 2, 12, 3, 8), Some((14, 1)));
        assert_eq!(bindings(0, 0, 8, 0, 0, 0), None);
        assert_eq!(bindings(0, 0, 0, 1, 0, 0), None);
        assert_eq!(bindings(0, 16, 0, 0, 0, 0), None);
        assert_eq!(bindings(0, 0, 0, 0, 4, 0), None);
        assert_eq!(bindings(0, 0, 0, 0, 0, 2), None);
    }

    #[test]
    fn radio_layout_preserves_small_frames_and_legacy_receiver_limits() {
        let plan = |length, quota| radio_layout(length, 4096, 102, 152, 148, quota);
        assert_eq!(plan(4096, 450), Some((41, 1)));
        assert_eq!(plan(4096, 452), Some((41, 2)));
        assert_eq!(plan(4096, 456), Some((41, 3)));
        assert_eq!(plan(4096, 447), Some((41, 3)));
        assert_eq!(plan(306, 450), Some((3, 3)));
        assert_eq!(radio_layout(4080, 4080, 102, 152, 148, 450), Some((40, 3)));
        for size in 1..=4096 {
            for quota in [447, 448, 450, 452, 456] {
                let (count, leading) = plan(size, quota).unwrap();
                assert!(count <= 41);
                let mut left = size;
                for i in 0..count {
                    assert!(left > 0);
                    left -= if i % 3 < leading { 102 } else { 99 };
                }
                assert!(left <= 0);
            }
        }
        assert_eq!(plan(4097, 450), None);
        assert_eq!(plan(0, 450), None);
        assert_eq!(radio_layout(256, 4096, 1, 152, 148, 450), None);
    }

    #[test]
    fn radio_wait_respects_whole_frames_spacing_and_burst() {
        let plan = FrameWindow {
            gap: 0,
            elapsed: 0,
            tokens: 1.0,
            rest: 0,
            window: 60,
            burst: 1,
        };
        let mut rows = [[60, 10], [0, 6], [0, 6], [0, 6]];
        assert_eq!(plan.byte_wait(10, &mut rows, 1), Some(180));
        assert_eq!(rows, [[60, 10], [120, 6], [180, 6], [240, 6]]);
        let mut partial = [[50, 6], [60, 4], [0, 6], [3, 4], [3, 6]];
        assert_eq!(plan.byte_wait(10, &mut partial, 2), Some(110));
        assert_eq!(partial, [[50, 6], [60, 4], [110, 6], [120, 4], [170, 6]]);
        let paced = FrameWindow {
            gap: 10,
            burst: 2,
            tokens: 2.0,
            ..plan
        };
        let mut spaced = [[0, 2], [3, 2], [3, 2], [3, 6], [3, 4]];
        assert_eq!(paced.byte_wait(10, &mut spaced, 0), Some(70));
        assert_eq!(spaced, [[60, 2], [63, 2], [70, 2], [120, 6], [130, 4]]);
        let after_rest = FrameWindow { rest: 30, ..paced };
        assert_eq!(after_rest.byte_wait(10, &mut [[0, 1], [3, 1]], 0), Some(50));
        assert_eq!(
            paced.byte_wait(i64::MAX, &mut [[0, i64::MAX], [i64::MAX, 1]], 0),
            Some(i64::MAX)
        );
    }

    #[test]
    fn radio_rejects_invalid_plans_before_consuming_scratch() {
        let plan = FrameWindow {
            gap: 0,
            elapsed: 0,
            tokens: 1.0,
            rest: 0,
            window: 60,
            burst: 1,
        };
        for (input, spent) in [
            ([[20, 2], [19, 4], [0, 4]], 2),
            ([[61, 2], [0, 4], [0, 4]], 1),
            ([[20, 7], [20, 4], [0, 4]], 2),
            ([[20, 2], [1, 4], [0, 4]], 1),
            ([[20, 2], [0, 4], [-1, 4]], 1),
            ([[20, 2], [0, 4], [0, 11]], 1),
            ([[20, 2], [0, 4], [0, 0]], 1),
            ([[20, 2], [0, 4], [0, 4]], 4),
        ] {
            let mut rows = input;
            assert_eq!(plan.byte_wait(10, &mut rows, spent), None);
            assert_eq!(rows, input);
        }
    }

    #[test]
    fn forwarding_preserves_direction_and_rejects_downgraded_siblings() {
        use ForwardSide::{Destination, Reply, Request};
        let hidden = ForwardPeer::default();
        assert!(hidden.allows(Destination));
        assert!(!hidden.allows(Request));
        assert!(
            !ForwardPeer {
                removed: true,
                ..hidden
            }
            .allows(Destination)
        );
        let peer = ForwardPeer {
            known: true,
            active: true,
            consent: true,
            ..hidden
        };
        let sibling = ForwardPeer {
            sibling: true,
            listed: true,
            current_link: true,
            local_confirmed: true,
            sharing: true,
            consent: false,
            ..peer
        };
        for side in [Destination, Request, Reply] {
            assert!(peer.allows(side));
            assert!(
                !ForwardPeer {
                    listed: true,
                    ..peer
                }
                .allows(side)
            );
            assert!(
                !ForwardPeer {
                    listed: true,
                    ..hidden
                }
                .allows(side)
            );
            assert!(
                !ForwardPeer {
                    revoked: true,
                    ..sibling
                }
                .allows(side)
            );
            assert!(
                !ForwardPeer {
                    current_link: false,
                    ..sibling
                }
                .allows(side)
            );
            assert_eq!(sibling.allows(side), side != Reply);
            assert_eq!(
                ForwardPeer {
                    sharing: false,
                    ..sibling
                }
                .allows(side),
                side == Destination
            );
            assert_eq!(
                ForwardPeer {
                    local_confirmed: false,
                    ..sibling
                }
                .allows(side),
                side == Destination
            );
        }
    }

    #[test]
    fn ingress_consumes_one_budget_between_monotonic_minute_boundaries() {
        let admit = ingress_window;
        assert_eq!(admit(80, 80, 59_999_999, 0, 599, 59), Some(0));
        assert_eq!(admit(80, 80, 59_999_999, 0, 599, 60), None);
        assert_eq!(admit(80, 80, 59_999_999, 0, 600, 0), None);
        assert_eq!(admit(80, 81, 59_999_999, 0, 600, 60), Some(1));
        assert_eq!(admit(80, 80, 59_999_999, 1, 1, 0), None);
        assert_eq!(admit(80, 79, 0, 0, 1, 0), None);
        assert_eq!(admit(0, 0, 60_000_000, 0, 1, 0), None);
        assert_eq!(admit(0, 2, 0, 0, 0, 1), None);
        assert_eq!(
            admit(0, i64::MAX, 59_999_999, 1, 600, 60),
            Some(153_722_867_281)
        );
    }

    #[test]
    fn withdrawal_preserves_only_independent_approved_routes() {
        for enabled in 0..=7 {
            for disabled in 0..=7 {
                for legacy in [true, false] {
                    for same in [true, false] {
                        for removed in [1, 2, 4] {
                            let kept = retained_grants(enabled, disabled, legacy, same, removed);
                            if enabled & disabled != 0 {
                                assert_eq!(kept, None);
                                continue;
                            }
                            let mask = kept.unwrap();
                            assert_eq!(mask & 8 != 0, same && legacy);
                            for route in [1, 2, 4] {
                                let had = enabled & route != 0 || (legacy && disabled & route == 0);
                                assert_eq!(mask & route != 0, same && removed != route && had);
                            }
                        }
                    }
                }
            }
        }
        assert_eq!(retained_grants(0, 0, true, true, 3), None);
        assert_eq!(retained_grants(8, 0, true, true, 4), None);
    }

    #[test]
    fn forwarding_counts_the_larger_encoding_and_preserves_return_direction() {
        use ForwardAdmission::{Reply, Request};
        let mut frame = ForwardFrame {
            sealed: true,
            supported: true,
            addressed: true,
            recipient_matches: true,
            to_sender: false,
            from_sender: true,
            return_endpoint: true,
            hints_empty: true,
        };
        assert_eq!(frame.admit(100, 200), Some(Request(200)));
        assert_eq!(frame.admit(200, 100), Some(Request(200)));
        assert_eq!(
            frame.admit(ENVELOPE_LIMIT, 0),
            Some(Request(ENVELOPE_LIMIT))
        );
        for size in [-1, ENVELOPE_LIMIT + 1, i64::MAX] {
            assert_eq!(frame.admit(1, size), None);
            assert_eq!(frame.admit(size, 1), None);
        }
        frame.from_sender = false;
        assert_eq!(frame.admit(ENVELOPE_LIMIT, 0), Some(Reply(ENVELOPE_LIMIT)));
        assert_eq!(frame.admit(1, 1), None);
        assert_eq!(frame.admit(0, 0), None);
        assert_eq!(frame.admit(ENVELOPE_LIMIT + 1, 0), None);
        frame.hints_empty = false;
        assert_eq!(frame.admit(1, 0), None);
        frame.hints_empty = true;
        frame.return_endpoint = false;
        assert_eq!(frame.admit(1, 0), None);
    }

    #[test]
    fn forwarding_preserves_both_daily_limits_and_rolls_only_forward() {
        let reserve = ForwardUsage::reserve;
        let cap = 8 * 1024 * 1024;
        assert_eq!(
            reserve(7, 7, 499, cap - 1, 1, 49, 499),
            Some(ForwardUsage {
                count: 500,
                bytes: cap as u32,
                rollover: false,
            })
        );
        assert_eq!(
            reserve(7, 8, 500, cap, 65536, 0, 0),
            Some(ForwardUsage {
                count: 1,
                bytes: 65536,
                rollover: true,
            })
        );
        assert_eq!(reserve(7, 6, 0, 0, 1, 0, 0), None);
        assert_eq!(reserve(7, 7, 500, 500, 1, 0, 0), None);
        assert_eq!(reserve(7, 7, 499, cap - 1, 2, 0, 0), None);
        assert_eq!(reserve(7, 8, 1, 0, 1, 0, 0), None);
        assert_eq!(reserve(7, 8, 0, 1, 1, 0, 0), None);
        assert_eq!(reserve(7, 8, 1, 65537, 1, 0, 0), None);
        assert_eq!(reserve(7, 7, 0, 0, 0, 0, 0), None);
        assert_eq!(reserve(7, 7, 0, 0, 65537, 0, 0), None);
        assert_eq!(reserve(7, 7, 0, 0, 1, 50, 50), None);
        assert_eq!(reserve(7, 7, 0, 0, 1, 1, 0), None);
        assert_eq!(reserve(7, 7, 0, 0, 1, 0, 500), None);
    }

    #[test]
    fn gateway_priority_and_incumbent_hysteresis_are_distinct() {
        let row = |flags, rtt, tie| Gateway { flags, rtt, tie };
        let scores = [
            row(0, 0.0, 0),
            row(1, 0.0, 0),
            row(3, 5.0, 1),
            row(3, 5.0, 0),
            row(3, 5.0, 0),
            row(7, 5.0, u32::MAX),
            row(15, 5.0, u32::MAX),
            row(31, 5.0, u32::MAX),
            row(3, 1.0, 0),
        ];
        let expected = vec![8, 6, 7, 5, 3, 4, 2, 1, 0];
        for (old, elected) in [(None, 8), (Some(0), 8), (Some(1), 8), (Some(2), 2)] {
            let result = Gateway::rank(&scores, old).unwrap();
            assert_eq!(result.0, expected);
            assert_eq!(result.1, elected);
        }
        assert_eq!(Gateway::rank(&scores, Some(9)), None);
        assert_eq!(Gateway::rank(&[row(32, 0.0, 0)], None), None);
        assert_eq!(Gateway::rank(&[Gateway::default(); 17], None), None);
        assert_eq!(Gateway::rank(&[], None), None);
    }

    #[test]
    fn chatmail_quota_expires_while_earlier_frames_are_paced() {
        let pacing = FrameWindow {
            gap: 500,
            elapsed: 0,
            tokens: 20.0,
            rest: 0,
            window: 60_000,
            burst: 20,
        };
        for (frames, wait) in [
            (20, 0),
            (50, 15_000),
            (51, 60_000),
            (70, 60_000),
            (71, 60_500),
            (100, 75_000),
            (101, 120_000),
        ] {
            assert_eq!(pacing.wait(&mut [0; 50], frames), Some(wait));
        }
    }

    #[test]
    fn rotating_quota_preserves_server_rest_and_bounds_work() {
        let pacing = FrameWindow {
            gap: 10,
            elapsed: 100,
            tokens: 4.0,
            rest: 12,
            window: 60,
            burst: 4,
        };
        assert_eq!(pacing.wait(&mut [0, 45, 55], 1), Some(22));
        assert_eq!(pacing.wait(&mut [0, 45, 55], 3), Some(55));
        assert_eq!(pacing.wait(&mut [0, 45, 55], 4), Some(82));
        assert_eq!(pacing.wait(&mut [50, 10], 2), None);
        assert_eq!(pacing.wait(&mut [-1, 0], 1), None);
        assert_eq!(pacing.wait(&mut [61], 1), None);
        assert_eq!(pacing.wait(&mut [], 1), None);
        assert_eq!(pacing.wait(&mut [0], MAX_PROJECTION + 1), None);
        assert_eq!(pacing.wait(&mut [0; MAX_PROJECTION + 1], 1), None);
        let stalled = FrameWindow {
            gap: i64::MAX,
            ..pacing
        };
        assert_eq!(stalled.wait(&mut [0], 2), Some(i64::MAX));
    }

    #[test]
    fn only_a_live_matrix_sdk_owner_can_refresh_a_login_in_place() {
        let local = SessionBinding {
            principal_matches: true,
            device_matches: true,
            login_matches: false,
            server_matches: true,
            sdk_owned: false,
        };
        let sdk = SessionBinding {
            sdk_owned: true,
            ..local
        };
        for carrier in [1, 2, 4] {
            assert_eq!(local.current(carrier), Some(false));
            assert_eq!(sdk.current(carrier), (carrier == 2).then_some(true));
            let changed = SessionBinding {
                login_matches: true,
                server_matches: false,
                ..local
            };
            assert_eq!(changed.current(carrier), Some(carrier == 1));
        }
        for changed in [
            SessionBinding {
                principal_matches: false,
                ..sdk
            },
            SessionBinding {
                device_matches: false,
                ..sdk
            },
            SessionBinding {
                server_matches: false,
                ..sdk
            },
        ] {
            assert_eq!(changed.current(2), Some(false));
        }
        assert_eq!(local.current(3), None);
    }

    #[test]
    fn projections_apply_only_credit_within_the_actual_burst() {
        let turn = Turn {
            tokens: 10.0,
            gap: 200_000,
            ahead: 9,
            ..Turn::default()
        };
        assert_eq!(turn.wait(), Some(1_800_000));
        assert_eq!(turn.wait_with_burst(10), Some(0));
        assert_eq!(turn.wait_with_burst(5), Some(1_000_000));
        assert_eq!(turn.wait_with_burst(0), None);
        assert_eq!(turn.wait_with_burst(i64::MAX), None);
        let half = Turn {
            tokens: 2.0,
            elapsed: 100_000,
            ahead: 3,
            ..turn
        };
        assert_eq!(half.wait_with_burst(10), Some(300_000));
        assert_eq!(
            Turn { rest: 750, ..half }.wait_with_burst(10),
            Some(800_750)
        );
        assert_eq!(
            Turn {
                quota_wait: 600,
                windows: 1,
                window: 4_000,
                ..half
            }
            .wait_with_burst(10),
            Some(304_600)
        );
        assert_eq!(
            Turn {
                ahead: i64::MAX,
                ..half
            }
            .wait_with_burst(10),
            Some(i64::MAX)
        );
    }

    #[test]
    fn named_wait_stops_refills_and_uses_the_later_quota_deadline() {
        let turn = Turn {
            gap: 100,
            elapsed: -900,
            tokens: 4.0,
            rest: 900,
            quota_wait: 600,
            ahead: 1,
            window: 10_000,
            windows: 2,
        };
        assert_eq!(turn.wait(), Some(21_100));
        assert_eq!(
            Turn {
                quota_wait: 1200,
                ..turn
            }
            .wait(),
            Some(21_300)
        );
        assert_eq!(
            Turn {
                ahead: i64::MAX,
                ..turn
            }
            .wait(),
            Some(i64::MAX)
        );
        assert_eq!(
            Turn {
                windows: i64::MAX,
                ..turn
            }
            .wait(),
            Some(i64::MAX)
        );
    }

    #[test]
    fn negative_clock_delta_cannot_advance_or_rewind_the_bucket() {
        let turn = Turn {
            gap: 10,
            tokens: 0.25,
            ..Turn::default()
        };
        assert_eq!(turn.wait(), Some(8));
        assert_eq!(
            Turn {
                elapsed: -100,
                ..turn
            }
            .wait(),
            Some(8)
        );
        assert_eq!(Turn { elapsed: 3, ..turn }.wait(), Some(5));
        assert_eq!(
            Turn {
                elapsed: 10,
                ..turn
            }
            .wait(),
            Some(0)
        );
        assert_eq!(
            Turn {
                tokens: f64::NAN,
                ..turn
            }
            .wait(),
            None
        );
    }

    #[test]
    fn restore_keeps_cursors_and_route_hints_but_retires_changed_sessions() {
        for mask in 0..=7 {
            let empty = BindingDelta::default();
            for delta in [
                BindingDelta {
                    presence: mask,
                    ..empty
                },
                BindingDelta {
                    principal: mask,
                    ..empty
                },
                BindingDelta {
                    device: mask,
                    ..empty
                },
                BindingDelta {
                    login: mask,
                    ..empty
                },
            ] {
                assert_eq!(delta.retire(), Some(mask));
            }
            assert_eq!(
                BindingDelta {
                    server: mask,
                    cursor: 7,
                    ..empty
                }
                .retire(),
                Some(mask & 6)
            );
            assert_eq!(
                BindingDelta {
                    cursor: mask,
                    ..empty
                }
                .retire(),
                Some(0)
            );
        }
        assert_eq!(
            BindingDelta {
                cursor: 8,
                ..Default::default()
            }
            .retire(),
            None
        );
    }

    #[test]
    fn retaining_a_named_wait_does_not_consume_a_new_slot() {
        let all = BudgetUse {
            waiting: u16::MAX,
            ..Default::default()
        };
        assert_eq!(all.select(16, true), Some(BudgetSlot::Reuse));
        assert_eq!(all.select(16, false), Some(BudgetSlot::Refuse));
        assert_eq!(all.select(15, false), None);
        let empty = BudgetUse::default();
        assert_eq!(empty.select(0, true), None);
        assert_eq!(empty.select(0, false), Some(BudgetSlot::Vacant));
        assert_eq!(empty.select(17, false), None);
    }

    #[test]
    fn preserve_in_flight_requests_debt_pacing_and_server_waits() {
        let mut state = BudgetUse {
            outstanding: 0x1111,
            waiting: 0x2222,
            spent: 0x4444,
            throttled: 0x8888,
        };
        assert_eq!(state.select(16, false), Some(BudgetSlot::Refuse));
        state.throttled &= !(1 << 15);
        assert_eq!(state.select(16, false), Some(BudgetSlot::Retire(15)));
        state.spent &= !(1 << 2);
        assert_eq!(state.select(16, false), Some(BudgetSlot::Retire(2)));
    }

    #[test]
    fn link_or_owner_replacement_cannot_inherit_a_grant() {
        let mut p = Permission {
            current_link: true,
            supported: true,
            owner_present: true,
            owner_matches: true,
            keep_legacy: true,
        };
        assert_eq!(p.resolve(None), Mode::Merge);
        assert_eq!(p.resolve(Some(Mode::Off)), Mode::Off);
        assert_eq!(p.resolve(Some(Mode::Relay)), Mode::Relay);
        p.owner_matches = false;
        assert_eq!(p.resolve(Some(Mode::Relay)), Mode::Off);
        p.keep_legacy = false;
        assert_eq!(p.resolve(None), Mode::Off);
        p.current_link = false;
        p.owner_matches = true;
        assert_eq!(p.resolve(Some(Mode::Merge)), Mode::Off);
    }
}
