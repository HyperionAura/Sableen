#![no_std]
#![forbid(unsafe_code)]

extern crate alloc;

use core::num::NonZeroUsize;
use core::ops::Range;

pub mod mp4;

/// Partition a half-open seek without rounding either end into another request.
pub fn block_ranges(
    range: Range<usize>,
    block: NonZeroUsize,
) -> impl Iterator<Item = Range<usize>> {
    let mut start = range.start;
    core::iter::from_fn(move || {
        if start >= range.end {
            return None;
        }
        let count = (range.end - start).min(block.get() - start % block);
        let part = start..start + count;
        start = part.end;
        Some(part)
    })
}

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
    fn seeks_preserve_partial_edges_without_overflow() {
        let block = NonZeroUsize::new(4).unwrap();
        assert!(block_ranges(2..11, block).eq([2..4, 4..8, 8..11]));
        assert!(block_ranges(9..9, block).next().is_none());
        let end = usize::MAX;
        assert!(block_ranges(end - 4..end, block).eq([end - 4..end - 3, end - 3..end]));
    }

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
