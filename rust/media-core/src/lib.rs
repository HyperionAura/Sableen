#![no_std]
#![forbid(unsafe_code)]

use core::num::NonZeroUsize;

/// Inclusive bounds for one HTTP byte range, clipped to the representation.
pub fn byte_range(header: &str, size: u64) -> Option<(u64, u64)> {
    let (unit, range) = header.trim().split_once('=')?;
    if !unit.eq_ignore_ascii_case("bytes") {
        return None;
    }
    let (start, end) = range.split_once('-')?;
    let last = size.checked_sub(1)?;
    if start.is_empty() {
        let length = decimal(end)?;
        return (length > 0).then_some((size.saturating_sub(length), last));
    }
    let start = decimal(start)?;
    let end = if end.is_empty() {
        last
    } else {
        decimal(end)?.min(last)
    };
    (start <= end).then_some((start, end))
}

fn decimal(text: &str) -> Option<u64> {
    let (first, rest) = text.as_bytes().split_first()?;
    let digit = |byte: u8| byte.wrapping_sub(b'0');
    let start = digit(*first);
    if start > 9 {
        return None;
    }
    rest.iter().try_fold(u64::from(start), |value, &byte| {
        let next = digit(byte);
        (next <= 9).then(|| value.saturating_mul(10).saturating_add(u64::from(next)))
    })
}

/// Splits a representation into bounded nonempty reads without a chunk table.
pub fn chunk_lengths(mut remaining: u64, limit: NonZeroUsize) -> impl Iterator<Item = usize> {
    core::iter::from_fn(move || {
        let count = remaining.min(limit.get() as u64);
        remaining -= count;
        (count != 0).then_some(count as usize)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn range_bounds_clip_without_wrapping() {
        assert_eq!(byte_range("Bytes=3-999999999999999999999", 8), Some((3, 7)));
        assert_eq!(byte_range("bytes=-10", 8), Some((0, 7)));
        assert_eq!(byte_range("bytes=-0", 8), None);
        assert_eq!(byte_range("bytes=9-", 8), None);
        assert_eq!(byte_range("bytes=0-", 0), None);
        assert_eq!(byte_range("bytes=0-2,4-8", 9), None);
        assert_eq!(byte_range("bytes=+3-", 8), None);
    }

    #[test]
    fn chunk_lengths_leave_a_short_final_read() {
        let limit = NonZeroUsize::new(4).unwrap();
        assert!(chunk_lengths(11, limit).eq([4, 4, 3]));
        assert!(chunk_lengths(0, limit).next().is_none());
        assert!(chunk_lengths(4, limit).eq([4]));
    }
}
