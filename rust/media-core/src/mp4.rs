//! Bounded MP4 box and sample indexing. Sample tables borrow the original
//! metadata. No decoder, file handle, network client or content key is needed.
use alloc::vec::Vec;
use core::ops::Range;

type Result<T> = core::result::Result<T, &'static str>;

const MAX_MOOV: usize = 32 << 20;
const MAX_SPANS: usize = 1_000_000;

fn take<'a, const N: usize>(bytes: &mut &'a [u8]) -> Result<&'a [u8; N]> {
    let (value, rest) = bytes.split_first_chunk().ok_or("truncated MP4 table")?;
    *bytes = rest;
    Ok(value)
}

fn word(bytes: &mut &[u8]) -> Result<usize> {
    Ok(u32::from_be_bytes(*take(bytes)?) as usize)
}

#[derive(Clone, Copy)]
struct Atom {
    start: usize,
    body: usize,
    end: usize,
    kind: [u8; 4],
}

impl Atom {
    fn header(mut bytes: &[u8], start: usize, end: usize) -> Result<Self> {
        let available = end.checked_sub(start).ok_or("MP4 box outside file")?;
        let short = word(&mut bytes)?;
        let kind = *take(&mut bytes)?;
        let (header, length) = match short {
            0 => (8, available),
            1 => (
                16,
                usize::try_from(u64::from_be_bytes(*take(&mut bytes)?))
                    .map_err(|_| "MP4 box size")?,
            ),
            length => (8, length),
        };
        if length < header || length > available {
            return Err("invalid MP4 box extent");
        }
        Ok(Self {
            start,
            body: start + header,
            end: start + length,
            kind,
        })
    }

    fn data(self, bytes: &[u8]) -> &[u8] {
        &bytes[self.body..self.end]
    }

    fn visit_children(
        self,
        bytes: &[u8],
        skip: usize,
        mut visit: impl FnMut(Self) -> Result<()>,
    ) -> Result<()> {
        if skip > self.end - self.body {
            return Err("truncated MP4 container");
        }
        let mut pos = self.body + skip;
        let mut count = 0;
        while pos < self.end {
            if count == 65536 {
                return Err("too many MP4 boxes");
            }
            let child = Self::header(&bytes[pos..self.end], pos, self.end)?;
            visit(child)?;
            count += 1;
            pos = child.end;
        }
        Ok(())
    }

    fn children(self, bytes: &[u8], skip: usize) -> Result<Vec<Self>> {
        let mut result = Vec::new();
        self.visit_children(bytes, skip, |child| {
            result.push(child);
            Ok(())
        })?;
        Ok(result)
    }

    fn child(self, bytes: &[u8], kind: &[u8; 4]) -> Result<Self> {
        let mut result = None;
        self.visit_children(bytes, 0, |child| {
            if &child.kind == kind && result.replace(child).is_some() {
                return Err("duplicate MP4 box");
            }
            Ok(())
        })?;
        result.ok_or("missing MP4 box")
    }

    fn erase(self, bytes: &mut [u8]) {
        // Keep chunk offsets valid even when moov precedes mdat.
        bytes[self.start + 4..self.start + 8].copy_from_slice(b"free");
        bytes[self.body..self.end].fill(0);
    }
}

fn one(atoms: &[Atom], kind: &[u8; 4]) -> Result<Atom> {
    let mut found = atoms.iter().filter(|a| &a.kind == kind);
    let atom = *found.next().ok_or("missing MP4 box")?;
    if found.next().is_some() {
        return Err("duplicate MP4 box");
    }
    Ok(atom)
}

// The input is limited to 512 MiB and a sample cannot exceed its mdat.
// Keep the persistent index at 32 bytes per span on 64-bit devices.
pub struct Span {
    pub file: Range<u32>,
    pub cipher_offset: u32,
    pub iv: [u8; 16],
    pub track: u32,
}

/// Top-level offsets are absolute. Children within `moov` use local offsets.
#[derive(Default)]
pub struct MovieBoxes {
    atoms: Vec<Atom>,
    size: usize,
}

impl MovieBoxes {
    /// The caller only has to supply the next box header, never the mdat payload.
    pub fn push(&mut self, header: &[u8], size: usize) -> Result<usize> {
        if size == 0 || size > 512 << 20 || self.size != 0 && self.size != size {
            return Err("invalid MP4 size");
        }
        if self.atoms.len() == 4096 {
            return Err("too many top-level boxes");
        }
        let pos = self.atoms.last().map_or(0, |atom| atom.end);
        let atom = Atom::header(header, pos, size)?;
        if &atom.kind == b"moof" {
            return Err("fragmented CENC MP4 is unsupported");
        }
        self.size = size;
        self.atoms.push(atom);
        Ok(atom.end)
    }

    pub fn metadata(&self) -> Result<Range<usize>> {
        if self.atoms.last().is_none_or(|atom| atom.end != self.size) {
            return Err("incomplete MP4 box scan");
        }
        let moov = one(&self.atoms, b"moov")?;
        if moov.end - moov.start > MAX_MOOV {
            return Err("MP4 movie metadata too large");
        }
        Ok(moov.start..moov.end)
    }

    pub fn index(self, data: &mut [u8], encrypted: bool) -> Result<MovieIndex> {
        let container = Atom::header(data, 0, data.len())?;
        if &container.kind != b"moov"
            || container.end != data.len()
            || self.metadata()?.len() != data.len()
        {
            return Err("inconsistent MP4 movie metadata");
        }
        let children = container.children(data, 0)?;
        if children.iter().any(|a| &a.kind == b"mvex") {
            return Err("fragmented CENC MP4 is unsupported");
        }
        if !encrypted {
            return Ok(MovieIndex::default());
        }
        let mdats: Vec<_> = self
            .atoms
            .iter()
            .filter(|a| &a.kind == b"mdat")
            .map(|a| a.body..a.end)
            .collect();
        let mut index = MovieIndex::default();
        for trak in children.iter().filter(|a| &a.kind == b"trak") {
            track(data, &mut index.spans, *trak, &mut index.ids, &mdats)?;
        }
        if index.ids.is_empty() {
            return Err("MP4 has no CENC track");
        }
        index.spans.sort_unstable_by_key(|s| s.file.start);
        if index
            .spans
            .windows(2)
            .any(|pair| pair[0].file.end > pair[1].file.start)
        {
            return Err("overlapping CENC samples");
        }
        for atom in children.iter().filter(|a| &a.kind == b"pssh") {
            atom.erase(data);
        }
        index.pssh = self
            .atoms
            .into_iter()
            .filter(|a| &a.kind == b"pssh")
            .collect();
        Ok(index)
    }
}

#[derive(Default)]
pub struct MovieIndex {
    pub ids: Vec<[u8; 16]>,
    pub spans: Vec<Span>,
    pssh: Vec<Atom>,
}

impl MovieIndex {
    pub fn patch_headers(&self, start: usize, bytes: &mut [u8]) {
        let end = start.saturating_add(bytes.len());
        let first = self.pssh.partition_point(|a| a.end <= start);
        for atom in self.pssh[first..].iter().take_while(|a| a.start < end) {
            let kind = atom.start + 4;
            let lo = start.max(kind);
            let hi = end.min(kind + 4);
            if lo < hi {
                bytes[lo - start..hi - start].copy_from_slice(&b"free"[lo - kind..hi - kind]);
            }
            let lo = start.max(atom.body);
            let hi = end.min(atom.end);
            if lo < hi {
                bytes[lo - start..hi - start].fill(0);
            }
        }
    }
}

fn track(
    data: &mut [u8],
    spans: &mut Vec<Span>,
    trak: Atom,
    ids: &mut Vec<[u8; 16]>,
    mdats: &[Range<usize>],
) -> Result<()> {
    let stbl = trak
        .child(data, b"mdia")?
        .child(data, b"minf")?
        .child(data, b"stbl")?
        .children(data, 0)?;
    let stsd = one(&stbl, b"stsd")?;
    let entries = stsd.children(data, 8)?;
    let Some(entry) = entries
        .iter()
        .find(|a| matches!(&a.kind, b"encv" | b"enca"))
    else {
        return Ok(());
    };
    if entries.len() != 1 || stsd.data(data)[..8] != [0, 0, 0, 0, 0, 0, 0, 1] {
        return Err("multiple CENC sample descriptions");
    }
    let skip = if &entry.kind == b"encv" {
        78
    } else {
        match entry.data(data).get(8..10) {
            Some([0, 0]) => 28,
            Some([0, 1]) => 44,
            _ => return Err("unsupported audio sample entry"),
        }
    };
    let sinf = one(&entry.children(data, skip)?, b"sinf")?;
    let original: [u8; 4] = sinf
        .child(data, b"frma")?
        .data(data)
        .try_into()
        .map_err(|_| "invalid original codec")?;
    let scheme = sinf.child(data, b"schm")?.data(data);
    if scheme.get(4..8) != Some(b"cenc") {
        return Err("expected CENC AES-CTR");
    }
    let tenc = sinf.child(data, b"schi")?.child(data, b"tenc")?.data(data);
    if tenc.len() != 24 || tenc[..7] != [0, 0, 0, 0, 0, 0, 1] || !matches!(tenc[7], 8 | 16) {
        return Err("unsupported CENC track defaults");
    }
    let kid: [u8; 16] = tenc[8..].try_into().map_err(|_| "invalid track KID")?;
    let key_index = match ids.iter().position(|id| id == &kid) {
        Some(index) => index,
        None if ids.len() < 64 => {
            ids.push(kid);
            ids.len() - 1
        }
        None => return Err("too many distinct CENC KIDs"),
    };
    if stbl
        .iter()
        .any(|a| matches!(&a.kind, b"sbgp" | b"sgpd") && a.data(data).get(4..8) == Some(b"seig"))
    {
        return Err("CENC sample-group overrides are unsupported");
    }
    let senc = one(&stbl, b"senc")?;
    index_samples(data, &stbl, senc, tenc[7] as usize, mdats, key_index, spans)?;
    data[entry.start + 4..entry.start + 8].copy_from_slice(&original);
    sinf.erase(data);
    senc.erase(data);
    for aux in stbl.iter().filter(|a| matches!(&a.kind, b"saiz" | b"saio")) {
        let fields = aux.data(data);
        if fields.get(3).is_some_and(|flags| flags & 1 == 0) || fields.get(4..8) == Some(b"cenc") {
            aux.erase(data);
        }
    }
    Ok(())
}

fn index_samples(
    data: &[u8],
    stbl: &[Atom],
    senc: Atom,
    iv_size: usize,
    mdats: &[Range<usize>],
    track: usize,
    spans: &mut Vec<Span>,
) -> Result<()> {
    let sizes = SampleSizes::open(stbl, data)?;
    let samples = sizes.count;
    let mut aux = senc.data(data);
    let flags = word(&mut aux)?;
    if !matches!(flags, 0 | 2) || word(&mut aux)? != samples || samples > MAX_SPANS {
        return Err("invalid sample encryption table");
    }
    visit_samples(data, stbl, sizes, |mut pos, end| {
        let length = end - pos;
        let m = mdats.partition_point(|m| m.end <= pos);
        if end > u32::MAX as usize || !mdats.get(m).is_some_and(|m| m.start <= pos && end <= m.end)
        {
            return Err("sample outside media data");
        }
        let mut iv = [0; 16];
        let (prefix, rest) = aux.split_at_checked(iv_size).ok_or("missing sample IV")?;
        iv[..iv_size].copy_from_slice(prefix);
        aux = rest;
        let count = if flags == 2 {
            u16::from_be_bytes(*take(&mut aux)?)
        } else {
            0
        };

        let mut cipher_offset = 0;
        for _ in 0..count.max(1) {
            let (clear, encrypted) = if count == 0 {
                (0, length)
            } else {
                (
                    usize::from(u16::from_be_bytes(*take(&mut aux)?)),
                    word(&mut aux)?,
                )
            };
            if clear > end - pos || encrypted > end - pos - clear {
                return Err("invalid CENC subsample extent");
            }
            pos += clear;
            if encrypted > 0 {
                if spans.len() == MAX_SPANS {
                    return Err("too many encrypted spans");
                }
                spans.push(Span {
                    file: pos as u32..(pos + encrypted) as u32,
                    iv,
                    cipher_offset,
                    track: track as u32,
                });
                cipher_offset += encrypted as u32;
                pos += encrypted;
            }
        }
        if pos != end {
            return Err("incomplete CENC subsample table");
        }
        Ok(())
    })?;
    if !aux.is_empty() {
        return Err("unmatched CENC sample tables");
    }
    Ok(())
}

fn table(atom: Atom, data: &[u8]) -> Result<&[u8]> {
    atom.data(data)
        .strip_prefix(&[0; 4])
        .ok_or("unsupported sample table version")
}

/// Resolve time to the last required byte across *both* tracks. A fraction of
/// the file size is not a time boundary for a variable bitrate movie.
pub fn prefix_lengths(data: &[u8], size: usize) -> Result<[usize; 5]> {
    if data.len() > MAX_MOOV || data.len() > size || size > 512 << 20 {
        return Err("invalid MP4 metadata size");
    }
    let moov = Atom::header(data, 0, data.len())?;
    if &moov.kind != b"moov" || moov.end - moov.start != data.len() {
        return Err("expected MP4 movie metadata");
    }
    let children = moov.children(data, 0)?;
    let (scale, duration) = clock(one(&children, b"mvhd")?.data(data))?;
    let mut limits = [0; 5];
    let mut total = 0;
    for track in children.iter().filter(|a| &a.kind == b"trak") {
        let media = track.child(data, b"mdia")?;
        let handler = media.child(data, b"hdlr")?.data(data);
        if !matches!(handler.get(8..12), Some(b"vide" | b"soun")) {
            continue;
        }
        let (rate, _) = clock(media.child(data, b"mdhd")?.data(data))?;
        let stbl = media
            .child(data, b"minf")?
            .child(data, b"stbl")?
            .children(data, 0)?;
        let sizes = SampleSizes::open(&stbl, data)?;
        total += sizes.count;
        if total > MAX_SPANS {
            return Err("too many MP4 samples");
        }
        let mut times = table(one(&stbl, b"stts")?, data)?;
        let rows = word(&mut times)?;
        if rows > sizes.count || times.len() != rows * 8 {
            return Err("invalid sample times");
        }

        let mut skip = 0;
        if let Ok(edits) = track.child(data, b"edts") {
            let entries = edits.child(data, b"elst")?.data(data);
            let mut rows = entries.get(8..).ok_or("truncated edit list")?;
            while !rows.is_empty() {
                let start = if entries[0] == 1 {
                    take::<8>(&mut rows)?;
                    i64::from_be_bytes(*take(&mut rows)?)
                } else {
                    take::<4>(&mut rows)?;
                    i64::from(i32::from_be_bytes(*take(&mut rows)?))
                };
                take::<4>(&mut rows)?;
                if start >= 0 {
                    skip = start as u128;
                    break;
                }
            }
        }
        let targets: [u128; 5] = core::array::from_fn(|i| {
            skip + (duration * rate * (i + 1) as u128).div_ceil(scale * 10)
        });
        let (mut remaining, mut delta, mut time) = (0, 0, 0u128);
        visit_samples(data, &stbl, sizes, |_, end| {
            if remaining == 0 {
                remaining = word(&mut times)?;
                delta = word(&mut times)?;
                if remaining == 0 {
                    return Err("invalid time run");
                }
            }
            if end > size {
                return Err("sample beyond file");
            }
            for (limit, target) in limits.iter_mut().zip(targets) {
                if time < target {
                    *limit = end.max(*limit);
                }
            }
            time += delta as u128;
            remaining -= 1;
            Ok(())
        })?;
        if remaining != 0 || !times.is_empty() {
            return Err("unmatched sample times");
        }
    }
    if limits[0] == 0 {
        return Err("no timed media");
    }
    Ok(limits)
}

fn clock(fields: &[u8]) -> Result<(u128, u128)> {
    let (scale, duration) = match fields.first() {
        Some(0) if fields.len() >= 20 => {
            let mut bytes = &fields[12..];
            (word(&mut bytes)?, word(&mut bytes)? as u128)
        }
        Some(1) if fields.len() >= 32 => {
            let mut bytes = &fields[20..];
            (
                word(&mut bytes)?,
                u64::from_be_bytes(*take(&mut bytes)?) as u128,
            )
        }
        _ => return Err("invalid movie clock"),
    };
    if scale == 0 || duration == 0 {
        return Err("missing movie duration");
    }
    Ok((scale as u128, duration))
}

fn visit_samples(
    data: &[u8],
    stbl: &[Atom],
    mut sizes: SampleSizes<'_>,
    mut visit: impl FnMut(usize, usize) -> Result<()>,
) -> Result<()> {
    let samples = sizes.count;
    let offsets = if stbl.iter().any(|a| &a.kind == b"co64") {
        one(stbl, b"co64")?
    } else {
        one(stbl, b"stco")?
    };
    let mut offsets_data = table(offsets, data)?;
    let chunks = word(&mut offsets_data)?;
    let mut mapping = table(one(stbl, b"stsc")?, data)?;
    let rows = word(&mut mapping)?;
    if rows == 0
        || rows > chunks
        || mapping.len() / 12 != rows
        || mapping.len() % 12 != 0
        || chunks > samples
    {
        return Err("invalid chunk mapping");
    }
    let mut next_chunk = word(&mut mapping)?;
    if next_chunk != 1 {
        return Err("missing first chunk mapping");
    }
    let mut per_chunk = 0;
    let mut seen = 0;
    for chunk in 1..=chunks {
        if chunk == next_chunk {
            per_chunk = word(&mut mapping)?;
            if per_chunk == 0 || word(&mut mapping)? != 1 {
                return Err("invalid chunk description");
            }
            next_chunk = if mapping.is_empty() {
                usize::MAX
            } else {
                let next = word(&mut mapping)?;
                if next <= chunk || next > chunks {
                    return Err("unordered chunk mapping");
                }
                next
            };
        }
        let mut pos = if &offsets.kind == b"co64" {
            usize::try_from(u64::from_be_bytes(*take(&mut offsets_data)?))
                .map_err(|_| "chunk offset")?
        } else {
            word(&mut offsets_data)?
        };
        if per_chunk > samples - seen {
            return Err("invalid samples per chunk");
        }
        for _ in 0..per_chunk {
            let length = sizes.next().ok_or("missing sample size")?;
            let end = pos.checked_add(length).ok_or("sample extent")?;
            visit(pos, end)?;
            pos = end;
            seen += 1;
        }
    }
    if seen != samples || !sizes.is_empty() || !offsets_data.is_empty() {
        return Err("unmatched MP4 sample tables");
    }
    Ok(())
}

/// `stsz` (fixed or per-sample) and `stz2` (4/8/16-bit) sample sizes.
struct SampleSizes<'a> {
    fixed: usize,
    count: usize,
    field: usize,
    index: usize,
    data: &'a [u8],
}

impl<'a> SampleSizes<'a> {
    fn open(stbl: &[Atom], data: &'a [u8]) -> Result<Self> {
        let mut tables = stbl.iter().filter(|a| matches!(&a.kind, b"stsz" | b"stz2"));
        let atom = tables.next().ok_or("missing sample sizes")?;
        if tables.next().is_some() {
            return Err("multiple sample size tables");
        }
        let fields = table(*atom, data)?;
        let (fixed, field, count, samples) = if &atom.kind == b"stsz" {
            let mut fields = fields;
            let fixed = word(&mut fields)?;
            let count = word(&mut fields)?;
            (fixed, 32, count, fields)
        } else {
            // stz2: 24 reserved bits, field_size, sample_count.
            let header = fields.get(..8).ok_or("truncated stz2")?;
            let field = usize::from(header[3]);
            let count =
                u32::from_be_bytes(header[4..8].try_into().map_err(|_| "truncated stz2")?) as usize;
            (0, field, count, &fields[8..])
        };
        if count > MAX_SPANS || !matches!(field, 4 | 8 | 16 | 32) {
            return Err("unsupported sample size table");
        }
        let expected = if fixed == 0 {
            (count * field).div_ceil(8)
        } else {
            0
        };
        if samples.len() != expected {
            return Err("sample size table length mismatch");
        }
        Ok(Self {
            fixed,
            count,
            field,
            index: 0,
            data: samples,
        })
    }

    fn next(&mut self) -> Option<usize> {
        if self.index == self.count {
            return None;
        }
        let value = if self.fixed != 0 {
            self.fixed
        } else {
            match self.field {
                4 => {
                    let byte = self.data[self.index / 2];
                    if self.index.is_multiple_of(2) {
                        usize::from(byte >> 4)
                    } else {
                        usize::from(byte & 15)
                    }
                }
                8 => usize::from(self.data[self.index]),
                16 => {
                    let at = self.index * 2;
                    usize::from(u16::from_be_bytes([self.data[at], self.data[at + 1]]))
                }
                32 => {
                    let at = self.index * 4;
                    usize::try_from(u32::from_be_bytes([
                        self.data[at],
                        self.data[at + 1],
                        self.data[at + 2],
                        self.data[at + 3],
                    ]))
                    .ok()?
                }
                _ => return None,
            }
        };
        self.index += 1;
        Some(value)
    }

    fn is_empty(&self) -> bool {
        self.index == self.count
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::vec;

    #[test]
    fn scan_skips_payloads_and_rejects_truncated_or_inconsistent_extents() {
        let mut incomplete = MovieBoxes::default();
        assert_eq!(incomplete.push(b"\0\0\0\x08moov", 16), Ok(8));
        assert!(incomplete.metadata().is_err());
        assert!(incomplete.push(b"\0\0\0\x08mdat", 24).is_err());
        assert_eq!(incomplete.push(b"\0\0\0\x08mdat", 16), Ok(16));
        assert_eq!(incomplete.metadata().unwrap(), 0..8);

        let mut root = MovieBoxes::default();
        assert_eq!(
            root.push(b"\0\0\0\x01mdat\0\0\0\0\0\x20\0\0", (2 << 20) + 8),
            Ok(2 << 20)
        );
        assert!(root.push(b"\0\0\0\x08moov", 1).is_err());
        assert!(root.push(b"\0\0\0\x01moov", (2 << 20) + 8).is_err());
        assert!(root.push(b"\0\0\0\x08moof", (2 << 20) + 8).is_err());
        let end = root.push(b"\0\0\0\0moov", (2 << 20) + 8).unwrap();
        assert_eq!(root.metadata().unwrap(), 2 << 20..end);
        let mut wrong_type = *b"\0\0\0\x08free";
        assert!(root.index(&mut wrong_type, false).is_err());
    }

    #[test]
    fn sample_sizes_borrow_metadata_and_single_box_lookup_rejects_duplicates() {
        let bytes = b"\0\0\0\x1cstsz\0\0\0\0\0\0\0\0\0\0\0\x02\0\0\0\x08\0\0\0\x11";
        let atom = Atom::header(bytes, 0, bytes.len()).unwrap();
        let mut samples = SampleSizes::open(&[atom], bytes).unwrap();
        assert_eq!(samples.data.as_ptr(), bytes[20..].as_ptr());
        assert_eq!(samples.next(), Some(8));
        assert_eq!(samples.next(), Some(17));
        let container = b"\0\0\0\x18moov\0\0\0\x08trak\0\0\0\x08trak";
        let root = Atom::header(container, 0, container.len()).unwrap();
        assert!(root.child(container, b"trak").is_err());
    }

    #[test]
    fn av_prefixes_follow_sample_times_and_reject_invalid_durations() {
        let file = include_bytes!("../../tests/data/cenc-av.mp4");
        let mut pos = 0;
        let atom = loop {
            let atom = Atom::header(&file[pos..], pos, file.len()).unwrap();
            if &atom.kind == b"moov" {
                break atom;
            }
            pos = atom.end;
        };
        let mut data = file[atom.start..atom.end].to_vec();
        let ends = prefix_lengths(&data, file.len()).unwrap();
        assert!(ends.windows(2).all(|pair| pair[0] < pair[1]));
        assert_ne!(ends[4], file.len() / 2);
        let timing = data.windows(4).position(|bytes| bytes == b"stts").unwrap();
        data[timing + 12..timing + 16].fill(0);
        assert!(prefix_lengths(&data, file.len()).is_err());
    }

    fn table_atom(kind: [u8; 4], body: &[u8]) -> (Vec<u8>, Atom) {
        let mut data = [0; 4].to_vec();
        data.extend_from_slice(body);
        let atom = Atom {
            kind,
            start: 0,
            body: 0,
            end: data.len(),
        };
        (data, atom)
    }

    fn sizes(data: &[u8], atom: Atom) -> Result<Vec<usize>> {
        let mut sizes = SampleSizes::open(&[atom], data)?;
        Ok(core::iter::from_fn(|| sizes.next()).collect())
    }

    #[test]
    fn sample_sizes_require_one_complete_table() {
        let (stsz_fixed, fixed_atom) = table_atom(*b"stsz", &[0, 0, 1, 0, 0, 0, 0, 3]);
        assert_eq!(sizes(&stsz_fixed, fixed_atom).unwrap(), [256, 256, 256]);

        let mut variable = vec![0, 0, 0, 0, 0, 0, 0, 3];
        variable.extend_from_slice(&[0, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0]);
        let (stsz, stsz_atom) = table_atom(*b"stsz", &variable);
        assert_eq!(sizes(&stsz, stsz_atom).unwrap(), [1, 256, 65536]);

        for (field, payload, expected) in [
            (4u8, &[0x12, 0x30][..], [1, 2, 3]),
            (8, &[1, 2, 3], [1, 2, 3]),
            (16, &[0, 1, 1, 0, 0, 2], [1, 256, 2]),
            (32, &[0, 0, 0, 1, 0, 0, 1, 0, 0, 1, 0, 0], [1, 256, 65536]),
        ] {
            let mut body = vec![0, 0, 0, field, 0, 0, 0, 3];
            body.extend_from_slice(payload);
            let (stz2, stz2_atom) = table_atom(*b"stz2", &body);
            assert_eq!(sizes(&stz2, stz2_atom).unwrap(), expected);
            assert!(SampleSizes::open(&[stz2_atom, stz2_atom], &stz2).is_err());
            assert!(
                SampleSizes::open(
                    &[Atom {
                        end: stz2_atom.end - 1,
                        ..stz2_atom
                    }],
                    &stz2
                )
                .is_err()
            );
            let mut extra = stz2.clone();
            extra.push(0);
            assert!(
                SampleSizes::open(
                    &[Atom {
                        end: extra.len(),
                        ..stz2_atom
                    }],
                    &extra
                )
                .is_err()
            );
        }
    }
}
