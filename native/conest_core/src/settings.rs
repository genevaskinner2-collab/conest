//! Conflict resolution for the three account settings sent in a single
//! authenticated legacy bundle. No wall clock or device ID is retained.

const LAST_MS: i64 = 8_640_000_000_000_000;
const SKEW_MS: i64 = 300_000;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Fields {
    /// Millisecond revisions for paid downloads, storage reserve and the
    /// Iroh limit, in that order. Only attributable writers have a revision.
    pub stamps: [Option<i64>; 3],
}

impl Fields {
    fn valid(&self) -> bool {
        self.stamps
            .iter()
            .flatten()
            .all(|n| (0..=LAST_MS).contains(n))
    }

    /// The local clock may have moved backwards. Outside the skew window,
    /// require the bundle to corroborate a field before advancing past it.
    /// Ignore an unadvanceable outlier, but never wrap a legitimate clock.
    pub fn next_ms(self, now: i64, bundle: Option<i64>) -> Option<i64> {
        if !(0..=LAST_MS).contains(&now)
            || bundle.is_some_and(|n| !(0..=LAST_MS).contains(&n))
            || !self.valid()
        {
            return None;
        }
        let edge = now + SKEW_MS;
        let mut next = now;
        if let Some(at) = bundle.filter(|&n| n <= edge) {
            next = next.max(at + 1);
        }
        for at in self.stamps.into_iter().flatten() {
            if at <= edge || (Some(at) == bundle && at < LAST_MS) {
                next = next.max(at + 1);
            }
        }
        (next <= LAST_MS).then_some(next)
    }

    /// Return the fields won by the authenticated sender. The adapter has
    /// checked skew and supplies the device-ID ordering at each position.
    /// Unattributed legacy writes retain their full sub-millisecond precision.
    pub fn winning_mask(self, offered_us: i64, bundle_us: Option<i64>, later_id: u8) -> Option<u8> {
        if !(0..=LAST_MS * 1000).contains(&offered_us)
            || bundle_us.is_some_and(|n| !(0..=LAST_MS * 1000).contains(&n))
            || later_id > 7
            || !self.valid()
        {
            return None;
        }
        let offered_ms = offered_us / 1000;
        let mut mask = 0;
        for (i, field) in self.stamps.into_iter().enumerate() {
            let bit = 1 << i;
            let newer = match field {
                None => bundle_us.is_none_or(|last| offered_us > last),
                Some(at) => offered_ms > at || (offered_ms == at && later_id & bit != 0),
            };
            if newer {
                mask |= bit;
            }
        }
        Some(mask)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const EMPTY: Fields = Fields { stamps: [None; 3] };

    #[test]
    fn only_a_corroborated_remote_edit_survives_large_clock_rollback() {
        let future = 5 + SKEW_MS + 1;
        let fields = Fields {
            stamps: [None, Some(future), Some(LAST_MS)],
        };
        assert_eq!(fields.next_ms(5, Some(future)), Some(future + 1));
        assert_eq!(fields.next_ms(5, None), Some(5));
        assert_eq!(fields.next_ms(5, Some(LAST_MS)), Some(5));
        assert_eq!(fields.next_ms(6, None), Some(future + 1));
        assert_eq!(EMPTY.next_ms(6, Some(future)), Some(future + 1));
        assert_eq!(EMPTY.next_ms(5, Some(future)), Some(5));
        assert_eq!(EMPTY.next_ms(LAST_MS, Some(LAST_MS)), None);
        assert_eq!(EMPTY.next_ms(LAST_MS, None), Some(LAST_MS));
        assert_eq!(EMPTY.next_ms(0, Some(0)), Some(1));
    }

    #[test]
    fn compare_each_field_with_its_writer_or_the_legacy_bundle() {
        let fields = Fields {
            stamps: [Some(23), None, Some(24)],
        };
        for later in 0..8 {
            assert_eq!(
                fields.winning_mask(23_060, Some(23_060), later),
                Some(later & 1)
            );
            assert_eq!(
                fields.winning_mask(23_061, Some(23_060), later),
                Some(later & 1 | 2)
            );
            assert_eq!(
                fields.winning_mask(24_000, None, later),
                Some(later & 4 | 3)
            );
        }
        assert_eq!(EMPTY.winning_mask(0, None, 0), Some(7));
        assert_eq!(EMPTY.winning_mask(0, Some(0), 7), Some(0));
    }

    #[test]
    fn invalid_inputs_never_choose_a_winner() {
        let invalid = Fields {
            stamps: [Some(-1), None, None],
        };
        assert_eq!(invalid.next_ms(4, None), None);
        assert_eq!(invalid.winning_mask(4, None, 0), None);
        assert_eq!(EMPTY.next_ms(i64::MAX, None), None);
        assert_eq!(EMPTY.winning_mask(i64::MAX, None, 0), None);
        assert_eq!(EMPTY.winning_mask(7, Some(-2), 0), None);
        assert_eq!(EMPTY.winning_mask(7, None, 8), None);
    }
}

impl Fields {
    /// An ordinary retry may preserve an exact, pre-clock bundle. A
    /// fresh offer after expiry always requires local field attribution.
    /// Never label another device's newer edit with our earlier timestamp,
    /// even if the resulting value happens to be the same.
    pub fn projection(
        self,
        offered_us: i64,
        bundle_us: Option<i64>,
        unchanged: u8,
        local_writer: u8,
        renew: bool,
    ) -> Option<u8> {
        if !(0..=LAST_MS * 1000).contains(&offered_us)
            || bundle_us.is_some_and(|n| !(0..=LAST_MS * 1000).contains(&n))
            || unchanged > 7
            || local_writer > 7
            || !self.valid()
        {
            return None;
        }
        if !renew && self.stamps == [None; 3] && bundle_us == Some(offered_us) {
            return Some(unchanged);
        }
        let mut keep = 0;
        for (i, stamp) in self.stamps.into_iter().enumerate() {
            if stamp.is_some_and(|ms| ms * 1000 == offered_us) {
                keep |= unchanged & local_writer & (1 << i);
            }
        }
        Some(keep)
    }
}

#[test]
fn retry_never_reasserts_a_siblings_edited_field() {
    let clocks = Fields {
        stamps: [Some(14), Some(15), Some(14)],
    };
    assert_eq!(
        clocks.projection(14_000, Some(15_000), 7, 7, false),
        Some(5)
    );
    assert_eq!(clocks.projection(14_000, Some(15_000), 7, 3, true), Some(1));
    assert_eq!(clocks.projection(14_000, Some(15_000), 6, 3, true), Some(0));
    assert_eq!(
        clocks.projection(14_001, Some(15_000), 7, 7, false),
        Some(0)
    );
    let legacy = Fields { stamps: [None; 3] };
    assert_eq!(
        legacy.projection(14_001, Some(14_001), 7, 0, false),
        Some(7)
    );
    assert_eq!(
        legacy.projection(14_001, Some(14_000), 7, 0, false),
        Some(0)
    );
    assert_eq!(legacy.projection(14_001, Some(14_001), 7, 0, true), Some(0));
    assert_eq!(legacy.projection(14_001, None, 7, 0, false), Some(0));
    assert_eq!(legacy.projection(-1, None, 7, 0, false), None);
    assert_eq!(clocks.projection(14_000, None, 8, 0, false), None);
}
