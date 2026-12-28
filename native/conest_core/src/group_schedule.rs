//! One immutable reservation window for a signed group file. The application
//! supplies live authorized providers in device-id order. An availability
//! bitmap excludes that peer's quarantined ranges. Existing requests and
//! durable ranges are both unavailable to the new window.

pub const MAX_PIECES: usize = 512;
pub const MAX_PROVIDERS: usize = 32;
pub const WINDOW: usize = 4;
const ACTIVE_PEERS: u32 = 3;
pub const WORDS: usize = MAX_PIECES / 64;

#[derive(Clone, Copy, Debug, Default)]
pub struct Pieces(pub [u64; WORDS]);

#[derive(Clone, Copy, Debug, Default)]
pub struct Provider {
    pub available: Pieces,
    pub bytes_per_second: f64,
    /// Includes both primary and speculative requests.
    pub in_flight: u8,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Reservation {
    pub piece: u16,
    pub provider: u8,
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Window {
    entries: [Reservation; WINDOW],
    len: usize,
}

impl Window {
    pub fn entries(&self) -> &[Reservation] {
        &self.entries[..self.len]
    }
}

impl Pieces {
    fn within(self, count: usize) -> bool {
        let full = count / 64;
        if full == WORDS {
            return true;
        }
        self.0[full] >> (count % 64) == 0 && self.0[full + 1..].iter().all(|word| *word == 0)
    }
}

/// Pick the rarest eligible piece, earliest on ties. The fastest provider
/// adjusted for its load wins each piece. Provider order breaks exact ties.
/// The caller still owns reservation tokens and rechecks every handoff.
pub fn reserve(
    count: usize,
    slots: usize,
    taken: Pieces,
    providers: &[Provider],
) -> Option<Window> {
    if !(1..=MAX_PIECES).contains(&count)
        || slots > WINDOW
        || providers.len() > MAX_PROVIDERS
        || !taken.within(count)
    {
        return None;
    }
    let mut support = [0u32; MAX_PIECES];
    let mut load = [0u8; MAX_PROVIDERS];
    let mut active = 0u32;
    let mut pending = 0usize;
    for (peer, provider) in providers.iter().enumerate() {
        if !provider.bytes_per_second.is_finite()
            || provider.bytes_per_second <= 0.0
            || !provider.available.within(count)
        {
            return None;
        }
        let bit = 1u32 << peer;
        load[peer] = provider.in_flight;
        if load[peer] != 0 {
            active |= bit;
            pending += load[peer] as usize;
        }
        // Transpose once. Each selection below scans at most 512 small
        // masks, even when every peer advertises the complete file.
        for word in 0..count.div_ceil(64) {
            let mut pieces = provider.available.0[word] & !taken.0[word];
            while pieces != 0 {
                let i = word * 64 + pieces.trailing_zeros() as usize;
                support[i] |= bit;
                pieces &= pieces - 1;
            }
        }
    }
    if active.count_ones() > ACTIVE_PEERS || pending + slots > 2 * WINDOW {
        return None;
    }
    let mut window = Window::default();
    for _ in 0..slots {
        let eligible = if active.count_ones() == ACTIVE_PEERS {
            active
        } else {
            u32::MAX
        };
        let mut piece = 0;
        let mut peers = 0u32;
        let mut rarity = u32::MAX;
        for (i, &mask) in support[..count].iter().enumerate() {
            let candidates = mask & eligible;
            let available = candidates.count_ones();
            if available != 0 && available < rarity {
                piece = i;
                peers = candidates;
                rarity = available;
                if rarity == 1 {
                    break;
                }
            }
        }
        if peers == 0 {
            break;
        }
        let mut best = 0;
        let mut best_score = -1.0;
        while peers != 0 {
            let peer = peers.trailing_zeros() as usize;
            peers &= peers - 1;
            let score = providers[peer].bytes_per_second / (load[peer] as f64 + 1.0);
            if score > best_score {
                best = peer;
                best_score = score;
            }
        }
        window.entries[window.len] = Reservation {
            piece: piece as u16,
            provider: best as u8,
        };
        window.len += 1;
        load[best] += 1;
        active |= 1u32 << best;
        support[piece] = 0;
    }
    Some(window)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn complete() -> Provider {
        Provider {
            available: Pieces([u64::MAX; WORDS]),
            bytes_per_second: 1.0,
            in_flight: 0,
        }
    }

    #[test]
    fn scarce_tail_and_three_peer_window() {
        let mut peers = [complete(); MAX_PROVIDERS];
        for peer in &mut peers[..31] {
            peer.available.0[7] >>= 1;
        }
        let selected = reserve(512, 4, Pieces::default(), &peers).unwrap();
        let pairs = selected
            .entries()
            .iter()
            .map(|r| (r.piece, r.provider))
            .collect::<Vec<_>>();
        assert_eq!(pairs, [(511, 31), (0, 0), (1, 1), (2, 0)]);
    }

    #[test]
    fn busy_peers_and_unavailable_ranges_are_not_bypassed() {
        let mut peers = [complete(); 4];
        for peer in &mut peers[..3] {
            peer.in_flight = 1;
            peer.available.0[0] &= !1;
        }
        peers[3].bytes_per_second = 100.0;
        peers[2].bytes_per_second = 2.0;
        let mut taken = Pieces::default();
        taken.0[0] = 2;
        let result = reserve(512, 1, taken, &peers).unwrap();
        assert_eq!(
            result.entries(),
            &[Reservation {
                piece: 2,
                provider: 2
            }]
        );
        assert!(
            reserve(512, 4, Pieces([u64::MAX; WORDS]), &peers)
                .unwrap()
                .entries()
                .is_empty()
        );
    }

    #[test]
    fn malformed_snapshots_fail_before_selection() {
        for (count, slots) in [(0, 1), (513, 1), (512, 5), (511, 1)] {
            assert!(reserve(count, slots, Pieces::default(), &[complete()]).is_none());
        }
        for rate in [0.0, -1.0, f64::INFINITY, f64::NAN] {
            let peer = Provider {
                bytes_per_second: rate,
                ..complete()
            };
            assert!(reserve(512, 1, Pieces::default(), &[peer]).is_none());
        }
        let busy = Provider {
            in_flight: 1,
            ..complete()
        };
        assert!(reserve(512, 1, Pieces::default(), &[busy; 4]).is_none());
        assert!(reserve(512, 1, Pieces::default(), &[complete(); 33]).is_none());
    }
}
