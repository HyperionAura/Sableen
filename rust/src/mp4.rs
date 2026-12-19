use std::io::{self, ErrorKind};

const MAX_MOOV: usize = 32 << 20;
const MAX_SPANS: usize = 1_000_000;

fn invalid(msg: &'static str) -> io::Error {
    io::Error::new(ErrorKind::InvalidData, msg)
}

fn take<'a, const N: usize>(bytes: &mut &'a [u8]) -> io::Result<&'a [u8; N]> {
    let (value, rest) = bytes
        .split_first_chunk()
        .ok_or(invalid("truncated MP4 table"))?;
    *bytes = rest;
    Ok(value)
}

fn word(bytes: &mut &[u8]) -> io::Result<usize> {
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
    fn header(mut bytes: &[u8], start: usize, end: usize) -> io::Result<Self> {
        let short = word(&mut bytes)?;
        let kind = *take(&mut bytes)?;
        let (header, length) = match short {
            0 => (8, end - start),
            1 => (
                16,
                usize::try_from(u64::from_be_bytes(*take(&mut bytes)?))
                    .map_err(|_| invalid("MP4 box size"))?,
            ),
            length => (8, length),
        };
        if length < header || length > end - start {
            return Err(invalid("invalid MP4 box extent"));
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

    fn children(self, bytes: &[u8], skip: usize) -> io::Result<Vec<Self>> {
        if skip > self.end - self.body {
            return Err(invalid("truncated MP4 container"));
        }
        let mut pos = self.body + skip;
        let mut result = Vec::new();
        while pos < self.end {
            if result.len() == 65536 {
                return Err(invalid("too many MP4 boxes"));
            }
            let child = Self::header(&bytes[pos..self.end], pos, self.end)?;
            result.push(child);
            pos = child.end;
        }
        Ok(result)
    }

    fn child(self, bytes: &[u8], kind: &[u8; 4]) -> io::Result<Self> {
        one(&self.children(bytes, 0)?, kind)
    }

    #[cfg(not(target_arch = "wasm32"))]
    fn erase(self, bytes: &mut [u8]) {
        // Keep chunk offsets valid even when moov precedes mdat.
        bytes[self.start + 4..self.start + 8].copy_from_slice(b"free");
        bytes[self.body..self.end].fill(0);
    }
}

fn one(atoms: &[Atom], kind: &[u8; 4]) -> io::Result<Atom> {
    let mut found = atoms.iter().filter(|a| &a.kind == kind);
    let atom = *found.next().ok_or(invalid("missing MP4 box"))?;
    if found.next().is_some() {
        return Err(invalid("duplicate MP4 box"));
    }
    Ok(atom)
}

#[cfg(not(target_arch = "wasm32"))]
pub(crate) use native::Movie;

#[cfg(not(target_arch = "wasm32"))]
mod native {
    use super::*;
    use crate::cenc::license::{KeyId, KeySet, Secret};
    use crate::cenc::source::Source;
    use aes::cipher::{KeyIvInit, StreamCipher, StreamCipherSeek};
    use std::ops::Range;
    use std::sync::OnceLock;
    use std::sync::atomic::AtomicBool;

    // The input is limited to 512 MiB and a sample cannot exceed its mdat.
    // Keep the persistent index at 32 bytes per span on 64-bit devices.
    struct Span {
        file: Range<u32>,
        cipher_offset: u32,
        iv: [u8; 16],
        track: u32,
    }

    pub(crate) struct Movie {
        source: Source,
        pub size: usize,
        // A loopback session owns one movie. Demand reads and speculative
        // ranges must observe the same revocation, including during retries.
        pub closed: AtomicBool,
        moov_start: usize,
        moov: Vec<u8>,
        top_level_pssh: Vec<Atom>,
        keys: Vec<Secret>,
        spans: Vec<Span>,
        prefixes: OnceLock<Option<[usize; 5]>>,
    }

    impl Movie {
        pub fn open(
            source: Source,
            size: usize,
            resolve: impl FnOnce(&[KeyId]) -> io::Result<KeySet>,
        ) -> io::Result<Self> {
            Self::parse(source, size, Some(resolve))
        }

        pub fn progressive(source: Source, size: usize) -> io::Result<Self> {
            Self::parse(source, size, None::<fn(&[KeyId]) -> io::Result<KeySet>>)
        }

        pub fn prefetch(&self, directory: &str, percent: u32) -> io::Result<bool> {
            if !(10..=50).contains(&percent) || !percent.is_multiple_of(10) {
                return Err(invalid("invalid prefetch percentage"));
            }
            let ends = self
                .prefixes
                .get_or_init(|| prefix_lengths(&self.moov, self.size).ok())
                .as_ref()
                .ok_or(invalid("unsupported MP4 timeline"))?;
            self.source.prefetch(
                self.size,
                ends[percent as usize / 10 - 1],
                directory,
                percent == 10,
                &self.closed,
            )
        }

        fn parse(
            source: Source,
            size: usize,
            resolve: Option<impl FnOnce(&[KeyId]) -> io::Result<KeySet>>,
        ) -> io::Result<Self> {
            let mut root = Vec::new();
            let mut pos = 0;
            // Nearby top-level boxes share one upstream range. The size in each
            // header lets us skip a large mdat without scanning its payload.
            let closed = AtomicBool::new(false);
            let mut window = [0; 4096];
            let mut buffered = 0..0;
            while pos < size {
                if root.len() == 4096 {
                    return Err(invalid("too many top-level boxes"));
                }
                let len = (size - pos).min(16);
                if pos + len > buffered.end {
                    let count = window.len().min(size - pos);
                    source.read(size, pos, &mut window[..count], &closed)?;
                    buffered = pos..pos + count;
                }
                let offset = pos - buffered.start;
                let a = Atom::header(&window[offset..offset + len], pos, size)?;
                if &a.kind == b"moof" {
                    return Err(invalid("fragmented CENC MP4 is unsupported"));
                }
                root.push(a);
                pos = a.end;
            }
            let moov = one(&root, b"moov")?;
            let length = moov.end - moov.start;
            if length > MAX_MOOV {
                return Err(invalid("MP4 movie metadata too large"));
            }
            let mut metadata = vec![0; length];
            let copied = if buffered.contains(&moov.start) {
                let count = (buffered.end - moov.start).min(length);
                let offset = moov.start - buffered.start;
                metadata[..count].copy_from_slice(&window[offset..offset + count]);
                count
            } else {
                0
            };
            if copied < length {
                source.read(size, moov.start + copied, &mut metadata[copied..], &closed)?;
            }
            let container = Atom::header(&metadata, 0, length)?;
            let children = container.children(&metadata, 0)?;
            if children.iter().any(|a| &a.kind == b"mvex") {
                return Err(invalid("fragmented CENC MP4 is unsupported"));
            }
            let mdats: Vec<_> = root
                .iter()
                .filter(|a| &a.kind == b"mdat")
                .map(|a| a.body..a.end)
                .collect();
            let mut movie = Self {
                source,
                size,
                closed,
                moov_start: moov.start,
                moov: metadata,
                top_level_pssh: root.into_iter().filter(|a| &a.kind == b"pssh").collect(),
                spans: Vec::new(),
                keys: Vec::new(),
                prefixes: OnceLock::new(),
            };
            let Some(resolve) = resolve else {
                movie.top_level_pssh.clear();
                return Ok(movie);
            };
            let mut ids = Vec::new();
            for trak in children.iter().filter(|a| &a.kind == b"trak") {
                movie.track(*trak, &mut ids, &mdats)?;
            }
            if ids.is_empty() {
                return Err(invalid("MP4 has no CENC track"));
            }
            movie.spans.sort_unstable_by_key(|s| s.file.start);
            if movie
                .spans
                .windows(2)
                .any(|p| p[0].file.end > p[1].file.start)
            {
                return Err(invalid("overlapping CENC samples"));
            }
            for atom in children.iter().filter(|a| &a.kind == b"pssh") {
                atom.erase(&mut movie.moov);
            }
            let mut keys = resolve(&ids)?;
            movie.keys = ids
                .iter()
                .map(|id| {
                    keys.remove(id)
                        .ok_or(invalid("missing content key for track KID"))
                })
                .collect::<io::Result<_>>()?;
            Ok(movie)
        }

        fn track(
            &mut self,
            trak: Atom,
            ids: &mut Vec<KeyId>,
            mdats: &[Range<usize>],
        ) -> io::Result<()> {
            let data = &self.moov;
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
                return Err(invalid("multiple CENC sample descriptions"));
            }
            let skip = if &entry.kind == b"encv" {
                78
            } else {
                match entry.data(data).get(8..10) {
                    Some([0, 0]) => 28,
                    Some([0, 1]) => 44,
                    _ => return Err(invalid("unsupported audio sample entry")),
                }
            };
            let sinf = one(&entry.children(data, skip)?, b"sinf")?;
            let original: [u8; 4] = sinf
                .child(data, b"frma")?
                .data(data)
                .try_into()
                .map_err(|_| invalid("invalid original codec"))?;
            let scheme = sinf.child(data, b"schm")?.data(data);
            if scheme.get(4..8) != Some(b"cenc") {
                return Err(invalid("expected CENC AES-CTR"));
            }
            let tenc = sinf.child(data, b"schi")?.child(data, b"tenc")?.data(data);
            if tenc.len() != 24 || tenc[..7] != [0, 0, 0, 0, 0, 0, 1] || !matches!(tenc[7], 8 | 16)
            {
                return Err(invalid("unsupported CENC track defaults"));
            }
            let kid: KeyId = tenc[8..]
                .try_into()
                .map_err(|_| invalid("invalid track KID"))?;
            let key_index = match ids.iter().position(|id| id == &kid) {
                Some(index) => index,
                None if ids.len() < 64 => {
                    ids.push(kid);
                    ids.len() - 1
                }
                None => return Err(invalid("too many distinct CENC KIDs")),
            };
            if stbl.iter().any(|a| {
                matches!(&a.kind, b"sbgp" | b"sgpd") && a.data(data).get(4..8) == Some(b"seig")
            }) {
                return Err(invalid("CENC sample-group overrides are unsupported"));
            }
            let senc = one(&stbl, b"senc")?;
            index_samples(
                data,
                &stbl,
                senc,
                tenc[7] as usize,
                mdats,
                key_index,
                &mut self.spans,
            )?;
            self.moov[entry.start + 4..entry.start + 8].copy_from_slice(&original);
            sinf.erase(&mut self.moov);
            senc.erase(&mut self.moov);
            for aux in stbl.iter().filter(|a| matches!(&a.kind, b"saiz" | b"saio")) {
                let fields = aux.data(&self.moov);
                if fields.get(3).is_some_and(|flags| flags & 1 == 0)
                    || fields.get(4..8) == Some(b"cenc")
                {
                    aux.erase(&mut self.moov);
                }
            }
            Ok(())
        }

        pub fn read(&self, start: usize, bytes: &mut [u8]) -> io::Result<()> {
            let end = start
                .checked_add(bytes.len())
                .filter(|&end| end <= self.size)
                .ok_or_else(|| invalid("range outside movie"))?;
            let lo = start.max(self.moov_start);
            let hi = end.min(self.moov_start + self.moov.len());
            if lo < hi {
                self.source
                    .read(self.size, start, &mut bytes[..lo - start], &self.closed)?;
                bytes[lo - start..hi - start]
                    .copy_from_slice(&self.moov[lo - self.moov_start..hi - self.moov_start]);
                self.source
                    .read(self.size, hi, &mut bytes[hi - start..], &self.closed)?;
            } else {
                self.source.read(self.size, start, bytes, &self.closed)?;
            }
            // A PSSH box can also be a sibling of moov. Keep its size (including
            // an extended size) intact even if a seek splits the four-byte type.
            let first = self.top_level_pssh.partition_point(|a| a.end <= start);
            for atom in self.top_level_pssh[first..]
                .iter()
                .take_while(|a| a.start < end)
            {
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
            let first = self.spans.partition_point(|s| s.file.end as usize <= start);
            for span in self.spans[first..]
                .iter()
                .take_while(|s| (s.file.start as usize) < end)
            {
                let lo = (span.file.start as usize).max(start);
                let hi = (span.file.end as usize).min(end);
                let mut cipher = ctr::Ctr128BE::<aes::Aes128>::new(
                    (&*self.keys[span.track as usize]).into(),
                    (&span.iv).into(),
                );
                cipher
                    .try_seek(
                        u64::from(span.cipher_offset) + (lo - span.file.start as usize) as u64,
                    )
                    .map_err(|_| invalid("invalid CTR position"))?;
                cipher
                    .try_apply_keystream(&mut bytes[lo - start..hi - start])
                    .map_err(|_| invalid("CTR counter exhausted"))?;
            }
            Ok(())
        }
    }

    fn index_samples(
        data: &[u8],
        stbl: &[Atom],
        senc: Atom,
        iv_size: usize,
        mdats: &[Range<usize>],
        track: usize,
        spans: &mut Vec<Span>,
    ) -> io::Result<()> {
        let sizes = SampleSizes::open(stbl, data)?;
        let samples = sizes.count;
        let mut aux = senc.data(data);
        let flags = word(&mut aux)?;
        if !matches!(flags, 0 | 2) || word(&mut aux)? != samples || samples > MAX_SPANS {
            return Err(invalid("invalid sample encryption table"));
        }
        visit_samples(data, stbl, sizes, |mut pos, end| {
            let length = end - pos;
            let m = mdats.partition_point(|m| m.end <= pos);
            if end > u32::MAX as usize
                || !mdats.get(m).is_some_and(|m| m.start <= pos && end <= m.end)
            {
                return Err(invalid("sample outside media data"));
            }
            let mut iv = [0; 16];
            let (prefix, rest) = aux
                .split_at_checked(iv_size)
                .ok_or(invalid("missing sample IV"))?;
            iv[..iv_size].copy_from_slice(prefix);
            aux = rest;
            let count = if flags == 2 {
                u16::from_be_bytes(*take(&mut aux)?)
            } else {
                0
            };
            // Each sample restarts CTR at its IV. Clear subsample bytes consume no keystream.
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
                    return Err(invalid("invalid CENC subsample extent"));
                }
                pos += clear;
                if encrypted > 0 {
                    if spans.len() == MAX_SPANS {
                        return Err(invalid("too many encrypted spans"));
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
                return Err(invalid("incomplete CENC subsample table"));
            }
            Ok(())
        })?;
        if !aux.is_empty() {
            return Err(invalid("unmatched CENC sample tables"));
        }
        Ok(())
    }
}

fn table(atom: Atom, data: &[u8]) -> io::Result<&[u8]> {
    atom.data(data)
        .strip_prefix(&[0; 4])
        .ok_or(invalid("unsupported sample table version"))
}

/// Resolve time to the last required byte across *both* tracks. A fraction of
/// the file size is not a time boundary for a variable bitrate movie.
pub(crate) fn prefix_lengths(data: &[u8], size: usize) -> io::Result<[usize; 5]> {
    if data.len() > MAX_MOOV || data.len() > size || size > 512 << 20 {
        return Err(invalid("invalid MP4 metadata size"));
    }
    let moov = Atom::header(data, 0, data.len())?;
    if &moov.kind != b"moov" || moov.end - moov.start != data.len() {
        return Err(invalid("expected MP4 movie metadata"));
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
            return Err(invalid("too many MP4 samples"));
        }
        let mut times = table(one(&stbl, b"stts")?, data)?;
        let rows = word(&mut times)?;
        if rows > sizes.count || times.len() != rows * 8 {
            return Err(invalid("invalid sample times"));
        }
        // Account for encoder priming / B-frame delay in the first media edit.
        let mut skip = 0;
        if let Ok(edits) = track.child(data, b"edts") {
            let entries = edits.child(data, b"elst")?.data(data);
            let mut rows = entries.get(8..).ok_or(invalid("truncated edit list"))?;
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
        let targets: [u128; 5] = std::array::from_fn(|i| {
            skip + (duration * rate * (i + 1) as u128).div_ceil(scale * 10)
        });
        let (mut remaining, mut delta, mut time) = (0, 0, 0u128);
        visit_samples(data, &stbl, sizes, |_, end| {
            if remaining == 0 {
                remaining = word(&mut times)?;
                delta = word(&mut times)?;
                if remaining == 0 {
                    return Err(invalid("invalid time run"));
                }
            }
            if end > size {
                return Err(invalid("sample beyond file"));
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
            return Err(invalid("unmatched sample times"));
        }
    }
    if limits[0] == 0 {
        return Err(invalid("no timed media"));
    }
    Ok(limits)
}

fn clock(fields: &[u8]) -> io::Result<(u128, u128)> {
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
        _ => return Err(invalid("invalid movie clock")),
    };
    if scale == 0 || duration == 0 {
        return Err(invalid("missing movie duration"));
    }
    Ok((scale as u128, duration))
}

fn visit_samples(
    data: &[u8],
    stbl: &[Atom],
    mut sizes: SampleSizes<'_>,
    mut visit: impl FnMut(usize, usize) -> io::Result<()>,
) -> io::Result<()> {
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
        return Err(invalid("invalid chunk mapping"));
    }
    let mut next_chunk = word(&mut mapping)?;
    if next_chunk != 1 {
        return Err(invalid("missing first chunk mapping"));
    }
    let mut per_chunk = 0;
    let mut seen = 0;
    for chunk in 1..=chunks {
        if chunk == next_chunk {
            per_chunk = word(&mut mapping)?;
            if per_chunk == 0 || word(&mut mapping)? != 1 {
                return Err(invalid("invalid chunk description"));
            }
            next_chunk = if mapping.is_empty() {
                usize::MAX
            } else {
                let next = word(&mut mapping)?;
                if next <= chunk || next > chunks {
                    return Err(invalid("unordered chunk mapping"));
                }
                next
            };
        }
        let mut pos = if &offsets.kind == b"co64" {
            usize::try_from(u64::from_be_bytes(*take(&mut offsets_data)?))
                .map_err(|_| invalid("chunk offset"))?
        } else {
            word(&mut offsets_data)?
        };
        if per_chunk > samples - seen {
            return Err(invalid("invalid samples per chunk"));
        }
        for _ in 0..per_chunk {
            let length = sizes.next().ok_or(invalid("missing sample size"))?;
            let end = pos.checked_add(length).ok_or(invalid("sample extent"))?;
            visit(pos, end)?;
            pos = end;
            seen += 1;
        }
    }
    if seen != samples || !sizes.is_empty() || !offsets_data.is_empty() {
        return Err(invalid("unmatched MP4 sample tables"));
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
    fn open(stbl: &[Atom], data: &'a [u8]) -> io::Result<Self> {
        let mut tables = stbl.iter().filter(|a| matches!(&a.kind, b"stsz" | b"stz2"));
        let atom = tables.next().ok_or(invalid("missing sample sizes"))?;
        if tables.next().is_some() {
            return Err(invalid("multiple sample size tables"));
        }
        let fields = table(*atom, data)?;
        let (fixed, field, count, samples) = if &atom.kind == b"stsz" {
            let mut fields = fields;
            let fixed = word(&mut fields)?;
            let count = word(&mut fields)?;
            (fixed, 32, count, fields)
        } else {
            // stz2: 24 reserved bits, field_size, sample_count.
            let header = fields.get(..8).ok_or(invalid("truncated stz2"))?;
            let field = usize::from(header[3]);
            let count = u32::from_be_bytes(
                header[4..8]
                    .try_into()
                    .map_err(|_| invalid("truncated stz2"))?,
            ) as usize;
            (0, field, count, &fields[8..])
        };
        if count > MAX_SPANS || !matches!(field, 4 | 8 | 16 | 32) {
            return Err(invalid("unsupported sample size table"));
        }
        let expected = if fixed == 0 {
            (count * field).div_ceil(8)
        } else {
            0
        };
        if samples.len() != expected {
            return Err(invalid("sample size table length mismatch"));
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

    #[test]
    fn av_prefixes_follow_sample_times_and_reject_invalid_durations() {
        let file = include_bytes!("../tests/data/cenc-av.mp4");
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

    fn sizes(data: &[u8], atom: Atom) -> io::Result<Vec<usize>> {
        let mut sizes = SampleSizes::open(&[atom], data)?;
        Ok(std::iter::from_fn(|| sizes.next()).collect())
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
