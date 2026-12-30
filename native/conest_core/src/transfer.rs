//! Direct attachment v2 geometry shared by file readers and resume checks.
//! The transport selects a supported block size before the first block.

pub const ATTACHMENT_BLOCK_SIZE: u32 = 128 * 1024;
pub const ATTACHMENT_IROH_BLOCK_SIZE: u32 = 1024 * 1024;
pub const ATTACHMENT_LAN_BLOCK_SIZE: u32 = 4 * 1024 * 1024;
pub const MAX_ATTACHMENT_BYTES: u64 = 2 * 1024 * 1024 * 1024;
pub const MAILBOX_LIMIT: u64 = 30 * 1024 * 1024;
pub const CHECKPOINT_BYTES: u64 = 8 * 1024 * 1024;
pub const CHECKPOINT_US: u64 = 2_000_000;

#[derive(Clone, Copy, Default)]
pub struct SendRoutes {
    pub direct_only: bool,
    pub lan: bool,
    pub online: bool,
    pub lan_binary: bool,
    pub lan_working: bool,
    pub iroh: bool,
    pub iroh_small: bool,
}

/// Choose once before announcing the file. Later transport switches must
/// keep the original authenticated offsets and block sizes.
pub fn send_block(routes: SendRoutes) -> u32 {
    let binary = routes.lan && routes.lan_binary;
    if !(routes.direct_only || routes.iroh || binary || routes.lan && !routes.online) {
        return ATTACHMENT_BLOCK_SIZE;
    }
    if routes.iroh && routes.iroh_small && !binary && !(routes.lan && routes.lan_working) {
        ATTACHMENT_IROH_BLOCK_SIZE
    } else {
        ATTACHMENT_LAN_BLOCK_SIZE
    }
}

pub fn inbound_window(block: u32) -> u8 {
    if block >= ATTACHMENT_LAN_BLOCK_SIZE {
        4
    } else if block > ATTACHMENT_BLOCK_SIZE {
        6
    } else {
        8
    }
}

/// Retained account objects use the deployed direct-mail geometry and
/// carry exactly one authenticated ciphertext, including its 16-byte tag.
/// A provider cannot turn a direct-only attachment into a retained file.
pub fn retained_piece_bytes(size: u64, block: u64, count: u64, index: u64) -> Option<u64> {
    if size == 0
        || size > MAILBOX_LIMIT
        || block != u64::from(ATTACHMENT_BLOCK_SIZE)
        || count != size.div_ceil(block)
        || index >= count
    {
        return None;
    }
    Some((size - index * block).min(block) + 16)
}

#[test]
fn retained_ranges_are_a_complete_bounded_partition() {
    let block = u64::from(ATTACHMENT_BLOCK_SIZE);
    for size in [1, block, block + 1, 16 * block - 1, MAILBOX_LIMIT] {
        let count = size.div_ceil(block);
        assert_eq!(
            (0..count)
                .map(|i| retained_piece_bytes(size, block, count, i).unwrap() - 16)
                .sum::<u64>(),
            size
        );
        assert_eq!(retained_piece_bytes(size, block, count, count), None);
        assert_eq!(retained_piece_bytes(size, block, count + 1, 0), None);
        assert_eq!(retained_piece_bytes(size, 0, count, 0), None);
    }
    assert_eq!(retained_piece_bytes(MAILBOX_LIMIT + 1, block, 241, 0), None);
    assert_eq!(retained_piece_bytes(u64::MAX, block, 1, 0), None);
}

/// A receiver waiting for a source can resume on the independent LAN
/// channel or on a registered adapter. Capability and permission must
/// describe the same adapter. No address or identity crosses this check.
pub fn has_file_source(
    registered: u64,
    bulk: u64,
    permitted: u64,
    lan_running: bool,
    lan_fresh: bool,
    lan_permitted: bool,
) -> bool {
    registered & bulk & permitted != 0 || lan_running && lan_fresh && lan_permitted
}

#[test]
fn stale_direct_endpoints_and_disjoint_carriers_cannot_resume_a_file() {
    for flags in 0..8 {
        let check = |registry, bulk, permitted| {
            has_file_source(
                registry,
                bulk,
                permitted,
                flags & 1 != 0,
                flags & 2 != 0,
                flags & 4 != 0,
            )
        };
        assert_eq!(check(0, 0, 0), flags == 7);
        assert_eq!(check(3, 5, 6), flags == 7);
        assert!(check(3, 5, 7));
        assert!(check(1 << 62, 1 << 62, 1 << 62));
    }
}

#[derive(Clone, Copy, Eq, PartialEq, Debug)]
#[repr(i64)]
pub enum Offer {
    Invalid = 0,
    RequiresDirect = 1,
    Admit = 2,
}

/// The caller checks the protocol, names, key material, authenticated
/// sender and explicit lab permission. A fixture cannot raise general caps.
pub fn offer(
    size: u64,
    block: u32,
    count: u32,
    age_us: i64,
    old_allowed: bool,
    fixture: bool,
) -> Offer {
    const DAY_US: i64 = 86_400_000_000;
    if age_us < -DAY_US || (!old_allowed && age_us > 30 * DAY_US) {
        return Offer::Invalid;
    }
    let expected = if let Some(layout) = BlockLayout::new(size, block) {
        layout.count()
    } else if fixture
        && matches!(size, 4_000_000_000 | 4_294_967_296)
        && block == ATTACHMENT_LAN_BLOCK_SIZE
    {
        size.div_ceil(u64::from(block)) as u32
    } else {
        return Offer::Invalid;
    };
    if count != expected {
        Offer::Invalid
    } else if size > MAILBOX_LIMIT && block == ATTACHMENT_BLOCK_SIZE {
        Offer::RequiresDirect
    } else {
        Offer::Admit
    }
}

#[cfg(test)]
mod deployed_tests {
    use super::*;
    #[test]
    fn a_legacy_or_disabled_route_never_negotiates_small_iroh_blocks() {
        let mut routes = SendRoutes {
            online: true,
            lan: true,
            ..SendRoutes::default()
        };
        assert_eq!(send_block(routes), ATTACHMENT_BLOCK_SIZE);
        routes.iroh = true;
        assert_eq!(send_block(routes), ATTACHMENT_LAN_BLOCK_SIZE);
        routes.iroh_small = true;
        assert_eq!(send_block(routes), ATTACHMENT_IROH_BLOCK_SIZE);
        routes.lan_working = true;
        assert_eq!(send_block(routes), ATTACHMENT_LAN_BLOCK_SIZE);
        routes.lan = false;
        assert_eq!(send_block(routes), ATTACHMENT_IROH_BLOCK_SIZE);
        routes.iroh = false;
        assert_eq!(send_block(routes), ATTACHMENT_BLOCK_SIZE);
        routes.direct_only = true;
        assert_eq!(send_block(routes), ATTACHMENT_LAN_BLOCK_SIZE);
        assert_eq!(inbound_window(ATTACHMENT_BLOCK_SIZE), 8);
        assert_eq!(inbound_window(ATTACHMENT_IROH_BLOCK_SIZE), 6);
        assert_eq!(inbound_window(ATTACHMENT_LAN_BLOCK_SIZE), 4);
    }

    #[test]
    fn exact_layout_time_and_fixture_boundaries() {
        use Offer::*;
        let check = |age, old| offer(1, ATTACHMENT_BLOCK_SIZE, 1, age, old, false);
        assert_eq!(check(-86_400_000_000, false), Admit);
        assert_eq!(check(-86_400_000_001, true), Invalid);
        assert_eq!(check(2_592_000_000_000, false), Admit);
        assert_eq!(check(2_592_000_000_001, false), Invalid);
        assert_eq!(check(i64::MAX, true), Admit);
        assert_eq!(
            offer(MAILBOX_LIMIT, ATTACHMENT_BLOCK_SIZE, 240, 0, false, false),
            Admit
        );
        assert_eq!(
            offer(
                MAILBOX_LIMIT + 1,
                ATTACHMENT_BLOCK_SIZE,
                241,
                0,
                false,
                false
            ),
            RequiresDirect
        );
        assert_eq!(
            offer(1 << 32, ATTACHMENT_LAN_BLOCK_SIZE, 1024, 0, false, false),
            Invalid
        );
        assert_eq!(
            offer(1 << 32, ATTACHMENT_LAN_BLOCK_SIZE, 1024, 0, false, true),
            Admit
        );
        assert_eq!(
            offer(
                4_000_000_000,
                ATTACHMENT_LAN_BLOCK_SIZE,
                954,
                0,
                false,
                true
            ),
            Admit
        );
        assert_eq!(
            offer(1 << 32, ATTACHMENT_IROH_BLOCK_SIZE, 4096, 0, false, true),
            Invalid
        );
        assert_eq!(
            offer(1 << 32, ATTACHMENT_LAN_BLOCK_SIZE, 1023, 0, false, true),
            Invalid
        );
    }
}

/// Count a verified bitmap without scanning it. This is progress accounting,
/// not descriptor admission. The controller also admits larger LAN fixtures
/// whose count still fits the deployed bitmap.
pub fn covered_bytes(
    size: u64,
    block_size: u64,
    count: u64,
    covered: u64,
    has_tail: bool,
) -> Option<u64> {
    if size == 0
        || block_size == 0
        || block_size > u64::from(ATTACHMENT_LAN_BLOCK_SIZE)
        || !(1..=16_384).contains(&count)
        || size.div_ceil(block_size) != count
        || covered > count
        || (has_tail && covered == 0)
        || (!has_tail && covered == count)
    {
        return None;
    }
    let tail = if has_tail {
        size - (count - 1) * block_size
    } else {
        0
    };
    Some((covered - u64::from(has_tail)) * block_size + tail)
}

/// A v2 progress receipt may count the short final block before any
/// earlier block. Its bytes must match one of those two bitmap shapes.
/// Legacy count-only heartbeats preserve an earlier exact observation.
pub fn progress_bytes(
    size: u64,
    block_size: u64,
    count: u64,
    received: u64,
    exact: Option<u64>,
    previous: u64,
    previous_bytes: u64,
) -> Option<u64> {
    if received < previous {
        return None;
    }
    let upper = covered_bytes(size, block_size, count, received, received == count)?;
    let valid = |blocks, bytes| {
        let tail = blocks == count || bytes < blocks * block_size;
        covered_bytes(size, block_size, count, blocks, tail) == Some(bytes)
    };
    if !valid(previous, previous_bytes) {
        return None;
    }
    let bytes = exact.unwrap_or(if received == previous {
        previous_bytes
    } else {
        upper
    });
    (bytes >= previous_bytes && valid(received, bytes)).then_some(bytes)
}

/// Only a durable vault publication pays down the file's dirty byte count.
/// A reversed clock cannot defer a full byte interval.
pub fn checkpoint_delay_us(received: u64, saved: u64, elapsed_us: i64) -> Option<u64> {
    let pending = received.checked_sub(saved)?;
    if pending == 0 {
        None
    } else if pending >= CHECKPOINT_BYTES {
        Some(0)
    } else {
        Some(CHECKPOINT_US.saturating_sub(elapsed_us.max(0) as u64))
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct BlockLayout {
    size: u64,
    block_size: u32,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct BlockRange {
    pub offset: u64,
    pub len: u32,
}

impl BlockLayout {
    pub fn new(size: u64, block_size: u32) -> Option<Self> {
        if !(1..=MAX_ATTACHMENT_BYTES).contains(&size)
            || !matches!(
                block_size,
                ATTACHMENT_BLOCK_SIZE | ATTACHMENT_IROH_BLOCK_SIZE | ATTACHMENT_LAN_BLOCK_SIZE
            )
        {
            return None;
        }
        Some(Self { size, block_size })
    }

    pub fn size(self) -> u64 {
        self.size
    }

    pub fn count(self) -> u32 {
        self.size.div_ceil(self.block_size as u64) as u32
    }

    pub fn range(self, index: u32) -> Option<BlockRange> {
        let offset = index as u64 * self.block_size as u64;
        if offset >= self.size {
            return None;
        }
        Some(BlockRange {
            offset,
            len: (self.size - offset).min(self.block_size as u64) as u32,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn out_of_order_tails_count_only_their_actual_bytes() {
        for block in [1 << 17, 1 << 20, 1 << 22] {
            let size = block * 3 + 9;
            assert_eq!(covered_bytes(size, block, 4, 1, true), Some(9));
            assert_eq!(covered_bytes(size, block, 4, 1, false), Some(block));
            assert_eq!(covered_bytes(size, block, 4, 4, true), Some(size));
            assert_eq!(covered_bytes(size, block, 4, 4, false), None);
            assert_eq!(covered_bytes(size, block, 4, 0, true), None);
            assert_eq!(covered_bytes(size, block, 5, 0, false), None);
            assert_eq!(covered_bytes(block * 4, block, 4, 1, true), Some(block));
        }
        assert_eq!(
            covered_bytes(4 << 30, 4 << 20, 1024, 1024, true),
            Some(4 << 30)
        );
        assert_eq!(covered_bytes(u64::MAX, 1 << 22, 16384, 0, false), None);
        assert_eq!(covered_bytes(1, 0, 1, 1, true), None);
    }

    #[test]
    fn receipts_preserve_sparse_progress_and_full_verification_heartbeats() {
        for block in [1 << 17, 1 << 20, 1 << 22] {
            let size = block * 3 + 9;
            let progress =
                |n, bytes, old, done| progress_bytes(size, block, 4, n, bytes, old, done);
            assert_eq!(progress(0, None, 0, 0), Some(0));
            assert_eq!(progress(1, Some(9), 0, 0), Some(9));
            assert_eq!(progress(1, None, 1, 9), Some(9));
            assert_eq!(progress(2, None, 1, 9), Some(2 * block));
            assert_eq!(progress(2, Some(block + 9), 1, 9), Some(block + 9));
            assert_eq!(progress(1, Some(block), 2, block + 9), None);
            assert_eq!(progress(2, Some(block + 9), 2, 2 * block), None);
            assert_eq!(progress(1, Some(10), 0, 0), None);
            assert_eq!(progress(3, Some(size), 0, 0), None);
            assert_eq!(progress(4, Some(size - 1), 0, 0), None);
            assert_eq!(progress(4, Some(size), 4, size), Some(size));
            assert_eq!(progress(4, None, 4, size), Some(size));
            assert_eq!(progress(4, None, 0, 1), None);
            assert_eq!(progress(u64::MAX, None, u64::MAX, u64::MAX), None);
        }
    }

    #[test]
    fn only_durable_bytes_and_elapsed_time_release_a_checkpoint() {
        assert_eq!(checkpoint_delay_us(1, 1, i64::MAX), None);
        assert_eq!(checkpoint_delay_us(1, 0, i64::MIN), Some(CHECKPOINT_US));
        assert_eq!(checkpoint_delay_us(CHECKPOINT_BYTES, 0, i64::MIN), Some(0));
        assert_eq!(checkpoint_delay_us(CHECKPOINT_BYTES, 1, 1_999_999), Some(1));
        assert_eq!(checkpoint_delay_us(CHECKPOINT_BYTES, 1, 2_000_000), Some(0));
    }

    #[test]
    fn exact_tail_first_and_resume_offsets_for_every_deployed_size() {
        for block_size in [
            ATTACHMENT_BLOCK_SIZE,
            ATTACHMENT_IROH_BLOCK_SIZE,
            ATTACHMENT_LAN_BLOCK_SIZE,
        ] {
            let block = block_size as u64;
            for size in [1, block, block + 1, 2 * block + 23, MAX_ATTACHMENT_BYTES] {
                let layout = BlockLayout::new(size, block_size).unwrap();
                let mut end = size;
                for index in (0..layout.count()).rev() {
                    let range = layout.range(index).unwrap();
                    assert_eq!(range.offset + range.len as u64, end);
                    assert!((1..=block_size).contains(&range.len));
                    if index + 1 != layout.count() {
                        assert_eq!(range.len, block_size);
                    }
                    end = range.offset;
                }
                assert_eq!(end, 0);
                assert_eq!(layout.range(layout.count()), None);
                assert_eq!(layout.range(u32::MAX), None);
            }
        }
    }

    #[test]
    fn shipping_limits_apply_before_reading_any_source() {
        for size in [0, MAX_ATTACHMENT_BYTES + 1, u64::MAX] {
            assert!(BlockLayout::new(size, ATTACHMENT_LAN_BLOCK_SIZE).is_none());
        }
        for block in [0, 1, 512 * 1024, ATTACHMENT_LAN_BLOCK_SIZE + 1, u32::MAX] {
            assert!(BlockLayout::new(1, block).is_none());
        }
        let largest = BlockLayout::new(MAX_ATTACHMENT_BYTES, ATTACHMENT_BLOCK_SIZE).unwrap();
        assert_eq!(largest.count(), 16384);
        assert_eq!(largest.range(16383).unwrap().len, ATTACHMENT_BLOCK_SIZE);
    }
}
