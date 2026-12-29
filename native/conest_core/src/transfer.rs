//! Direct attachment v2 geometry shared by file readers and resume checks.
//! The transport selects a supported block size before the first block.

pub const ATTACHMENT_BLOCK_SIZE: u32 = 128 * 1024;
pub const ATTACHMENT_IROH_BLOCK_SIZE: u32 = 1024 * 1024;
pub const ATTACHMENT_LAN_BLOCK_SIZE: u32 = 4 * 1024 * 1024;
pub const MAX_ATTACHMENT_BYTES: u64 = 2 * 1024 * 1024 * 1024;
pub const CHECKPOINT_BYTES: u64 = 8 * 1024 * 1024;
pub const CHECKPOINT_US: u64 = 2_000_000;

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
