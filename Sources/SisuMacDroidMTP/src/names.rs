//! Name rules for a directory listing. Identity is the exact UTF-8 bytes; two
//! names that differ only in Unicode normalization are different objects.

use std::collections::HashMap;

/// Whether a device-supplied name can appear as one Finder path component.
/// Invalid names are reported, never rewritten.
pub fn is_valid_component(name: &str) -> bool {
    !name.is_empty() && name != "." && name != ".." && !name.contains('/') && !name.contains('\0')
}

/// For each name, whether another entry in the same folder has identical bytes.
/// MTP allows duplicates; a path cannot address one of them unambiguously.
pub fn duplicate_flags<'a>(names: impl IntoIterator<Item = &'a str>) -> Vec<bool> {
    let names: Vec<&[u8]> = names.into_iter().map(str::as_bytes).collect();
    let mut counts: HashMap<&[u8], usize> = HashMap::with_capacity(names.len());
    for name in &names {
        *counts.entry(name).or_insert(0) += 1;
    }
    names.iter().map(|name| counts[name] > 1).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_components_that_escape_or_truncate() {
        for bad in ["", ".", "..", "a/b", "a\0b"] {
            assert!(!is_valid_component(bad), "{bad:?} should be invalid");
        }
        for good in [" leading", "a\nb.txt", "quote\"", "...", "Caf\u{e9}"] {
            assert!(is_valid_component(good), "{good:?} should be valid");
        }
    }

    #[test]
    fn duplicates_are_keyed_by_bytes_not_canonical_equality() {
        let composed = "Caf\u{e9}.jpg";
        let decomposed = "Cafe\u{301}.jpg";
        let flags = duplicate_flags([composed, decomposed, "a.jpg", "a.jpg", "b.jpg"]);
        assert_eq!(flags, [false, false, true, true, false]);
    }
}
