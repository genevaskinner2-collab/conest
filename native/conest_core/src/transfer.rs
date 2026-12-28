//! Direct attachment v2 geometry shared by file readers and resume checks.
//! The transport selects a supported block size before the first block.

pub const ATTACHMENT_BLOCK_SIZE: u32 = 128 * 1024;
pub const ATTACHMENT_IROH_BLOCK_SIZE: u32 = 1024 * 1024;
pub const ATTACHMENT_LAN_BLOCK_SIZE: u32 = 4 * 1024 * 1024;
pub const MAX_ATTACHMENT_BYTES: u64 = 2 * 1024 * 1024 * 1024;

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
