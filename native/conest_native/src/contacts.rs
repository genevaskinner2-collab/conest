//! Three bits per row, low-order row first. The remaining arguments are
//! bit masks. At most one bounded leaf call for a 20-row page.
use conest_core::contacts::{Action, Local, Page};

#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_page_v1(count: i64, states: i64, removed: i64, room: i64) -> i64 {
    if !(0..=20).contains(&count) || states >> (count * 3) != 0 || removed >> count != 0 {
        return -1;
    }
    let Some(mut page) = u16::try_from(room).ok().and_then(Page::new) else {
        return -1;
    };
    let mut result = 0;
    for i in 0..count {
        let local = match (states >> (i * 3)) & 7 {
            0 => Local::Protected,
            1 => Local::Vacant,
            2 => Local::SameSource,
            3 => Local::IncomingPreferred,
            4 => Local::CurrentPreferred,
            _ => return -1,
        };
        let code = match page.next_action(local, removed & (1 << i) != 0) {
            Action::Keep => 0,
            Action::Propose => 1,
            Action::Revise => 2,
            Action::Withdraw => 3,
            Action::Remember => 4,
        };
        result |= code << (i * 3);
    }
    result
}

/// The sole missing timestamp sentinel is -1. Negative return values
/// have no usable cursor. All six arguments fit in registers on 64-bit.
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_cursor_v1(
    turn: i64,
    now: i64,
    debit: i64,
    received: i64,
    offset: i64,
    mutations: i64,
) -> i64 {
    use conest_core::contacts::{Turn, cursor};
    let turn = match turn {
        0 => Turn::Pull,
        1 => Turn::Serve,
        2 => Turn::Accept,
        3 => Turn::Retry,
        _ => return -1,
    };
    let Ok(offset) = u16::try_from(offset) else {
        return -1;
    };
    if !matches!(mutations, 0 | 1) {
        return -1;
    }
    cursor(
        turn,
        now,
        (debit != -1).then_some(debit),
        (received != -1).then_some(received),
        offset,
        mutations == 1,
    )
    .map_or(-1, i64::from)
}

#[cfg(test)]
mod tests {
    use super::conest_contact_page_v1 as page;
    #[test]
    fn rejects_invalid_and_caps_admission() {
        assert_eq!(page(21, 0, 0, 0), -1);
        assert_eq!(page(1, 5, 0, 1), -1);
        assert_eq!(page(1, 1, 2, 1), -1);
        assert_eq!(page(20, -1, 0, 1), -1);
        assert_eq!(page(2, 9, 0, 1), 1);
        assert_eq!(
            page(3, 1 | (2 << 3) | (4 << 6), 7, 0),
            4 | (3 << 3) | (3 << 6)
        );
    }

    #[test]
    fn cursor_boundary_refuses_invalid_or_stale_values() {
        use super::conest_contact_cursor_v1 as select;
        assert_eq!(select(0, 100, -1, -1, 20, 1), 20);
        assert_eq!(select(2, 100, 90, -1, 20, 0), 20);
        assert_eq!(select(2, 100, -1, -1, 20, 1), -1);
        assert_eq!(select(4, 100, -1, -1, 20, 1), -1);
        assert_eq!(select(0, 100, -2, -1, 20, 1), -1);
        assert_eq!(select(0, 100, -1, -1, 20, 2), -1);
        assert_eq!(select(0, 100, -1, -1, 65536, 0), -1);
        assert_eq!(select(0, 100, -1, -1, -1, 0), -1);
    }
}

/// Bits 0..2 carry the accepted sibling capabilities. Bits 3 and 4
/// retire contact and history operations respectively. No pointers.
#[unsafe(no_mangle)]
pub extern "C" fn conest_sibling_protocols_v1(prior: i64, offered: i64, order: i64) -> i64 {
    let (Ok(prior), Ok(offered), -1..=1) = (u8::try_from(prior), u8::try_from(offered), order)
    else {
        return -1;
    };
    let Some(update) = conest_core::contacts::protocols(prior, offered, order.cmp(&0)) else {
        return -1;
    };
    i64::from(update.accepted)
        | (i64::from(update.retire_repair) << 3)
        | (i64::from(update.retire_history) << 4)
}

#[cfg(test)]
mod protocol_tests {
    use super::conest_sibling_protocols_v1 as select;

    #[test]
    fn protocol_abi_checks_every_argument() {
        for bad in [-1, 8, 256, i64::MAX] {
            assert_eq!(select(bad, 0, 1), -1);
            assert_eq!(select(0, bad, -1), -1);
        }
        for bad in [i64::MIN, -2, 2, i64::MAX] {
            assert_eq!(select(0, 0, bad), -1);
        }
        assert_eq!(select(7, 0, 1), 24);
        assert_eq!(select(7, 0, -1), 7);
        assert_eq!(select(7, 4, 0), 12);
        assert_eq!(select(0, 2, 1), 0);
    }
}

/// Grant, local removal, known identity, protected decision, matching
/// account and keys, explicit replacement. No contact data leaves Dart.
#[unsafe(no_mangle)]
pub extern "C" fn conest_contact_link_v1(flags: u32) -> i32 {
    use conest_core::contacts::{LinkAction, LinkContact};
    if flags >= 64 {
        return -1;
    }
    let input = LinkContact {
        granted: flags & 1 != 0,
        removed: flags & 2 != 0,
        known: flags & 4 != 0,
        protected: flags & 8 != 0,
        same_identity: flags & 16 != 0,
        replace: flags & 32 != 0,
    };
    match input.resolve() {
        LinkAction::KeepLocal => 0,
        LinkAction::Import => 1,
        LinkAction::Conflict => 2,
        LinkAction::Merge => 3,
        LinkAction::Replace => 4,
    }
}

#[cfg(test)]
mod link_tests {
    #[test]
    fn preserves_local_refusal_before_any_replacement() {
        let plan = super::conest_contact_link_v1;
        for (flags, code) in [
            (1, 1),
            (3, 0),
            (5, 2),
            (21, 3),
            (53, 4),
            (55, 0),
            (61, 0),
            (64, -1),
        ] {
            assert_eq!(plan(flags), code);
        }
    }
}
