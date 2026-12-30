//! Reconcile a startup inventory with the current vault. Names are dense
//! local ordinals. No filenames or object IDs need to cross the boundary.

pub const LIMIT: usize = 1 << 20;

#[derive(Default)]
struct Name {
    // An id-based name can alias one content name. A content name can
    // have many aliases, but must never itself redirect to other content.
    target: u32,
    content: bool,
    ambiguous: bool,
    reserved: bool,
    access: i64,
}

pub struct Candidates {
    pub used: i64,
    /// Oldest first, breaking ties in observation order. The owner must
    /// recheck the file and charge space only after a successful deletion.
    pub oldest: Vec<(usize, i64)>,
}

/// References contain (id key, content key, last access in us, reserved).
/// Each observed file contains (key, bytes, access in us, reserved).
/// Zero is a verified file without a reference. -1 is an eligible whole
/// group file, whose access time comes from its own directory.
pub fn candidates(
    references: &[[i64; 4]],
    files: &[[i64; 4]],
    unclaimed: i64,
) -> Option<Candidates> {
    if unclaimed < 0 || references.len().checked_add(files.len())? > LIMIT {
        return None;
    }
    let mut names = Vec::new();
    names.resize_with(2 * references.len() + 1, Name::default);
    for &[alias, content, access, reserved] in references {
        let alias = usize::try_from(alias).ok()?;
        let content = usize::try_from(content).ok()?;
        if alias == 0 || content == 0 || !(0..=1).contains(&reserved) {
            return None;
        }
        let id = names.get_mut(alias)?;
        id.ambiguous |= id.target != 0 && id.target as usize != content;
        id.target = u32::try_from(content).ok()?;
        let key = names.get_mut(content)?;
        if !key.content || key.access < access {
            key.access = access;
        }
        key.content = true;
        key.reserved |= reserved != 0;
    }
    // A conflicting restored ID protects all of its possible targets,
    // including the one encountered before the conflict was known.
    for &[alias, content, ..] in references {
        let alias = alias as usize;
        let content = content as usize;
        if names[alias].ambiguous || (names[alias].content && alias != content) {
            names[alias].reserved = true;
            names[content].reserved = true;
        }
    }
    let mut used = unclaimed;
    let mut oldest = Vec::new();
    for (index, &[name, bytes, modified, reserved]) in files.iter().enumerate() {
        if bytes < 0 || !(0..=1).contains(&reserved) {
            return None;
        }
        if name == -1 {
            if reserved == 0 && bytes > 0 {
                used = used.checked_add(bytes)?;
                oldest.push((index, modified));
            }
            continue;
        }
        // Even a pinned or unrecognized file consumes cache space.
        used = used.checked_add(bytes)?;
        let name = usize::try_from(name).ok()?;
        let id = names.get(name)?;
        let key = if id.target == 0 {
            id
        } else {
            &names[id.target as usize]
        };
        if reserved == 0 && !id.reserved && !key.reserved && key.content {
            oldest.push((index, key.access));
        }
    }
    oldest.sort_unstable_by_key(|&(index, access)| (access, index));
    Some(Candidates { used, oldest })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shared_access_is_the_latest_for_all_copies_and_one_pin_protects_every_copy() {
        let mut refs = [[1, 2, -10, 0], [3, 2, 4, 0], [4, 4, -5, 0]];
        let files = [
            [1, 2, 0, 0],
            [2, 2, 0, 0],
            [3, 2, 0, 0],
            [4, 1, 0, 0],
            [-1, 7, 3, 0],
            [-1, 100, -90, 1],
            [0, 30, -95, 0],
        ];
        let all = candidates(&refs, &files, 5).unwrap();
        assert_eq!(all.used, 49);
        assert_eq!(all.oldest, [(3, -5), (4, 3), (0, 4), (1, 4), (2, 4)]);
        refs[0][3] = 1;
        let pinned = candidates(&refs, &files, 5).unwrap();
        assert_eq!(pinned.used, 49);
        assert_eq!(pinned.oldest, [(3, -5), (4, 3)]);
    }

    #[test]
    fn a_conflicting_alias_cannot_authorize_either_content_key() {
        let files = [[1, 4, 0, 0], [2, 4, 0, 0], [3, 4, 0, 0], [4, 4, 0, 0]];
        for refs in [
            [[1, 2, 1, 0], [1, 3, 2, 0], [4, 2, 3, 0]],
            [[1, 2, 1, 0], [2, 3, 2, 0], [4, 2, 3, 0]],
            [[1, 2, 1, 0], [2, 1, 2, 0], [4, 2, 3, 0]],
        ] {
            let plan = candidates(&refs, &files, 0).unwrap();
            assert!(plan.oldest.is_empty());
            assert_eq!(plan.used, 16);
        }
    }

    #[test]
    fn rejects_bad_indices_invalid_reservations_and_overflow() {
        for row in [[0, 1, 0, 0], [1, 3, 0, 0], [1, 2, 0, -1]] {
            assert!(candidates(&[row], &[], 0).is_none());
        }
        for row in [[1, 2, 0, 0], [-2, 3, 0, 0], [0, -1, 0, 0], [-1, 8, 0, 2]] {
            assert!(candidates(&[], &[row], 0).is_none());
        }
        assert!(candidates(&[], &[[0, i64::MAX, 0, 0]], 1).is_none());
        assert!(candidates(&[], &[], -1).is_none());
    }

    #[test]
    fn one_large_alias_set_is_folded_once() {
        let count = 40_000;
        let refs: Vec<_> = (1..=count).map(|id| [id, count + 1, id, 0]).collect();
        let files: Vec<_> = (1..=count).map(|id| [id, 1, 0, 0]).collect();
        let plan = candidates(&refs, &files, 0).unwrap();
        assert_eq!(plan.used, count);
        assert_eq!(plan.oldest.len(), count as usize);
        for (index, &(position, access)) in plan.oldest.iter().enumerate() {
            assert_eq!((position, access), (index, count));
        }
    }
}
