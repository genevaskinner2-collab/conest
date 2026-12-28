//! Plan one account's next owner-signed projection. The caller supplies
//! effective certificates in verified list order, after identity, approval
//! and revocation checks. Only the owner writer can apply these changes.

pub const LIMIT: usize = 16;
const HOLD_US: i64 = 24 * 60 * 60 * 1_000_000;
const MAX_US: i64 = 100_000_000 * HOLD_US;

#[derive(Clone, Copy, Debug, Default)]
pub struct Candidate {
    /// One bit in this account's old projection, or zero for a sibling.
    pub existing: u16,
    pub first_seen_us: Option<i64>,
}

#[derive(Clone, Copy, Debug)]
pub struct AccountProjection {
    pub group_size: u8,
    pub account_size: u8,
    /// The owner's bit if this is the owner account, otherwise zero.
    pub owner: u16,
    pub privileged: bool,
    pub newer_list: bool,
    pub new_revocations: bool,
    pub now_us: i64,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Change {
    pub removed: u16,
    /// Positions in the new list, never positions in the old projection.
    pub added: u16,
    pub wake: Option<u8>,
    pub pin: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
    Invalid,
    OwnerLost,
}

impl AccountProjection {
    pub fn plan(self, candidates: &[Candidate]) -> Result<Change, Refusal> {
        if !(1..=LIMIT).contains(&usize::from(self.group_size))
            || self.account_size > self.group_size
            || candidates.len() > LIMIT
            || !(-MAX_US..=MAX_US).contains(&self.now_us)
            || self.owner.count_ones() > 1
            || (self.owner == 0 && self.account_size == self.group_size)
            || (self.owner != 0 && !self.privileged)
        {
            return Err(Refusal::Invalid);
        }
        let projected = ((1u32 << self.account_size) - 1) as u16;
        if self.owner & !projected != 0 {
            return Err(Refusal::Invalid);
        }
        let mut removed = projected;
        let mut eligible = 0u16;
        let mut wake = None;
        let mut earliest = i64::MAX;
        for (index, candidate) in candidates.iter().enumerate() {
            let bit = candidate.existing;
            if bit != 0 {
                if !bit.is_power_of_two() || removed & bit == 0 {
                    return Err(Refusal::Invalid);
                }
                removed &= !bit;
                continue;
            }
            if self.privileged {
                let Some(first) = candidate.first_seen_us else {
                    continue;
                };
                // A missing or unrepresentable first-seen time never grants
                // an elevated role. Clock rollback postpones the grant.
                if !(-MAX_US..=MAX_US - HOLD_US).contains(&first) {
                    continue;
                }
                let due = first + HOLD_US;
                if due > self.now_us {
                    if due < earliest {
                        earliest = due;
                        wake = Some(index as u8);
                    }
                    continue;
                }
            }
            eligible |= 1 << index;
        }
        if removed & self.owner != 0 {
            return Err(Refusal::OwnerLost);
        }
        // Removals free slots before any addition. A full legacy projection
        // can still pin a newer list once without signing repeated no-ops.
        let mut pin = removed != 0 || self.new_revocations || (self.newer_list && eligible != 0);
        let room = LIMIT - usize::from(self.group_size) + removed.count_ones() as usize;
        let mut added = 0u16;
        for _ in 0..room {
            if eligible == 0 {
                break;
            }
            added |= 1u16 << eligible.trailing_zeros();
            eligible &= eligible - 1;
            pin = true;
        }
        Ok(Change {
            removed,
            added,
            wake,
            pin,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn account() -> AccountProjection {
        AccountProjection {
            group_size: 16,
            account_size: 2,
            owner: 0,
            privileged: false,
            newer_list: false,
            new_revocations: false,
            now_us: HOLD_US,
        }
    }

    fn row(existing: u16, first_seen_us: Option<i64>) -> Candidate {
        Candidate {
            existing,
            first_seen_us,
        }
    }

    #[test]
    fn removals_free_slots_before_candidates_are_ranked() {
        let group = account();
        let rows = [row(0, None), row(2, None), row(0, None)];
        assert_eq!(
            group.plan(&rows),
            Ok(Change {
                removed: 1,
                added: 1,
                pin: true,
                wake: None
            })
        );
        let full = [row(1, None), row(0, None), row(2, None)];
        assert_eq!(group.plan(&full), Ok(Change::default()));
        for (newer_list, new_revocations) in [(true, false), (false, true)] {
            let updated = AccountProjection {
                newer_list,
                new_revocations,
                ..group
            };
            assert_eq!(
                updated.plan(&full),
                Ok(Change {
                    pin: true,
                    ..Change::default()
                })
            );
        }
    }

    #[test]
    fn privileged_authority_needs_a_full_day_and_wakes_for_the_earliest_waiter() {
        let mut group = AccountProjection {
            group_size: 4,
            privileged: true,
            owner: 2,
            ..account()
        };
        let rows = [
            row(0, None),
            row(0, Some(99)),
            row(0, Some(1)),
            row(0, Some(0)),
            row(2, None),
            row(0, Some(MAX_US)),
        ];
        let at = group.plan(&rows).unwrap();
        assert_eq!((at.removed, at.added, at.wake), (1, 8, Some(2)));
        group.now_us -= 1;
        let early = group.plan(&rows).unwrap();
        assert_eq!((early.added, early.wake), (0, Some(3)));
        group.now_us += 100;
        let after = group.plan(&rows).unwrap();
        assert_eq!((after.added, after.wake), (14, None));
        assert_eq!(group.plan(&rows[..4]), Err(Refusal::OwnerLost));
    }

    #[test]
    fn every_four_device_transition_respects_order_and_the_global_limit() {
        for size in 4..=16 {
            let group = AccountProjection {
                group_size: size,
                account_size: 3,
                ..account()
            };
            for code in 0..256 {
                let mut retained = 0u16;
                let mut invalid = false;
                let mut expected = Vec::new();
                let rows = std::array::from_fn::<_, 4, _>(|index| {
                    let old = (code >> (2 * index)) & 3;
                    if old == 0 {
                        expected.push(index);
                        return row(0, None);
                    }
                    let bit = 1u16 << (old - 1);
                    invalid |= retained & bit != 0;
                    retained |= bit;
                    row(bit, None)
                });
                let result = group.plan(&rows);
                if invalid {
                    assert_eq!(result, Err(Refusal::Invalid));
                    continue;
                }
                let lost = 7 ^ retained;
                let room = 16 - size as usize + lost.count_ones() as usize;
                let added = expected
                    .into_iter()
                    .take(room)
                    .fold(0, |mask, i| mask | (1 << i));
                let plan = result.unwrap();
                assert_eq!((plan.removed, plan.added, plan.wake), (lost, added, None));
                assert_eq!(plan.pin, lost | added != 0);
            }
        }
    }
}
