//! One immutable event in, four network plans out. No strings, identifiers,
//! allocations or persistent handles cross this boundary.
use conest_core::adaptation::{Budget, Cost, Fanout, Mode, Plan, Power, Resources, Setting};

fn boolean(value: u32) -> Option<Option<bool>> {
    match value {
        0 => Some(None),
        1 => Some(Some(false)),
        2 => Some(Some(true)),
        _ => None,
    }
}

fn resources(bits: u32) -> Option<Resources> {
    let setting = match bits & 7 {
        0 => Setting::Balanced,
        1 => Setting::Eco,
        2 => Setting::Fast,
        3 => Setting::Cold,
        4 => Setting::Automatic,
        _ => return None,
    };
    let fixed = match (bits >> 3) & 3 {
        0 => None,
        1 => Some(Mode::Unconstrained),
        2 => Some(Mode::Limited),
        _ => Some(Mode::Saver),
    };
    let percent = match bits >> 11 {
        0 => None,
        n @ 1..=101 => Some((n - 1) as u8),
        _ => return None,
    };
    Some(Resources {
        setting,
        fixed,
        phone: bits & 32 != 0,
        power: Power {
            has_battery: boolean((bits >> 6) & 3)?,
            charging: boolean((bits >> 8) & 3)?,
            saver: bits & 1024 != 0,
            percent,
        },
    })
}

fn encode(plan: Plan) -> i64 {
    let mode = match plan.mode {
        Mode::Unconstrained => 0,
        Mode::Limited => 1,
        Mode::Saver => 2,
    };
    let budget = match plan.budget {
        Budget::Full => 0,
        Budget::Reduced => 1,
        Budget::Eco => 2,
        Budget::Cold => 3,
        Budget::Saver => 4,
    };
    let fanout = match plan.fanout {
        Fanout::Single => 0,
        Fanout::Escalating => 1,
        Fanout::All => 2,
    };
    mode | (budget << 2)
        | (fanout << 5)
        | (i64::from(plan.quiet_foreground) << 7)
        | (i64::from(plan.quiet_background) << 8)
        | (i64::from(plan.periodic) << 9)
}

/// Two low bits for the resolved setting, then ten per network class.
#[unsafe(no_mangle)]
pub extern "C" fn conest_energy_plan_v1(bits: u32) -> i64 {
    let Some(input) = resources(bits) else {
        return -1;
    };
    let mut result = match input.effective() {
        Setting::Balanced => 0,
        Setting::Eco => 1,
        Setting::Fast => 2,
        Setting::Cold => 3,
        Setting::Automatic => return -1,
    };
    for (i, cost) in [Cost::Unmetered, Cost::Metered, Cost::Roaming, Cost::Offline]
        .into_iter()
        .enumerate()
    {
        result |= encode(input.plan(cost)) << (2 + 10 * i);
    }
    result
}

#[cfg(test)]
mod tests {
    use super::conest_energy_plan_v1 as plan;

    #[test]
    fn wire_values_and_invalid_readings() {
        assert_eq!(
            plan(0),
            (0x25 << 32) | (0x1a5 << 22) | (0xa5 << 12) | (0x1a5 << 2)
        );
        assert_eq!(plan(4 | 32) & 3, 3);
        assert_eq!(plan(4 | 32 | 8) & 3, 0);
        assert_eq!((plan(1024) >> 2) & 1023, 0x12);
        assert_eq!((plan(2) >> 2) & 1023, 0x3c0);
        for invalid in [5, 6, 7, 3 << 6, 3 << 8, 102 << 11, u32::MAX] {
            assert_eq!(plan(invalid), -1);
        }
    }
}
