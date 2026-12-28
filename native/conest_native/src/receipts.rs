use conest_core::receipts::{Ready, Selection};

/// One synchronous selection per envelope. Both masks use all 64 bits.
/// -1 means malformed input, 0 means idle. The low two bits select the
/// lane (1 urgent, 2 read, 3 ordinary), the rest give the count.
#[unsafe(no_mangle)]
pub extern "C" fn conest_receipt_next_v1(
    deliveries: i64,
    reads: i64,
    urgent: i64,
    covered: i64,
    batched: i64,
    limit: i64,
) -> i64 {
    let (Ok(deliveries), Ok(reads), Ok(limit)) = (
        u32::try_from(deliveries),
        u32::try_from(reads),
        u32::try_from(limit),
    ) else {
        return -1;
    };
    if !(0..=1).contains(&batched) {
        return -1;
    }
    let ready = Ready {
        deliveries,
        reads,
        urgent: urgent as u64,
        covered: covered as u64,
    };
    match ready.next(batched == 1, limit) {
        None => -1,
        Some(Selection::Idle) => 0,
        Some(Selection::Urgent(n)) => (i64::from(n) << 2) | 1,
        Some(Selection::Read) => 6,
        Some(Selection::Delivered(n)) => (i64::from(n) << 2) | 3,
    }
}

#[cfg(test)]
mod tests {
    use super::conest_receipt_next_v1 as select;

    #[test]
    fn preserves_the_high_urgent_slot_and_checks_scalars() {
        assert_eq!(select(64, 63, -1, i64::MAX, 1, 32), 5);
        assert_eq!(select(64, 64, -1, -1, 1, 32), 6);
        assert_eq!(select(80, 0, 0, 0, 1, 100), 323);
        assert_eq!(select(4, 0, 0, 0, 0, 32), 7);
        assert_eq!(select(0, 0, 0, 0, 0, 32), 0);
        assert_eq!(select(-1, 0, 0, 0, 0, 32), -1);
        assert_eq!(select(3, -1, 0, 0, 0, 32), -1);
        assert_eq!(select(3, 0, 0, 0, 2, 32), -1);
        assert_eq!(select(3, 0, 0, 0, 0, 1 << 32), -1);
        assert_eq!(select(3, 0, 0, 0, 1, 0), -1);
    }
}
