pub(crate) use sableen_media_core::mp4::prefix_lengths;

#[cfg(not(target_arch = "wasm32"))]
pub(crate) use native::Movie;

#[cfg(not(target_arch = "wasm32"))]
mod native {
    use super::prefix_lengths;
    use sableen_media_core::mp4::{MovieBoxes, MovieIndex};
    use std::io::{self, Write};

    use crate::cenc::license::{KeyId, KeySet, Secret};
    use crate::cenc::source::Source;
    use aes::cipher::{KeyIvInit, StreamCipher, StreamCipherSeek};
    use std::ops::Range;
    use std::sync::OnceLock;
    use std::sync::atomic::AtomicBool;

    fn invalid(message: &'static str) -> io::Error {
        io::Error::new(io::ErrorKind::InvalidData, message)
    }

    pub(crate) struct Movie {
        source: Source,
        pub size: usize,
        pub closed: AtomicBool,
        moov_start: usize,
        moov: Vec<u8>,
        index: MovieIndex,
        keys: Vec<Secret>,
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
            let mut root = MovieBoxes::default();
            let mut pos = 0;
            let closed = AtomicBool::new(false);
            let mut window = [0; 4096];
            let mut buffered = 0..0;
            while pos < size {
                let len = (size - pos).min(16);
                if pos + len > buffered.end {
                    let count = window.len().min(size - pos);
                    source.read(size, pos, &mut window[..count], &closed)?;
                    buffered = pos..pos + count;
                }
                let offset = pos - buffered.start;
                pos = root
                    .push(&window[offset..offset + len], size)
                    .map_err(invalid)?;
            }
            let moov = root.metadata().map_err(invalid)?;
            let length = moov.len();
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
            let index = root
                .index(&mut metadata, resolve.is_some())
                .map_err(invalid)?;
            let keys = if let Some(resolve) = resolve {
                let mut keys = resolve(&index.ids)?;
                index
                    .ids
                    .iter()
                    .map(|id| {
                        keys.remove(id)
                            .ok_or_else(|| invalid("missing content key for track KID"))
                    })
                    .collect::<io::Result<_>>()?
            } else {
                Vec::new()
            };
            Ok(Self {
                source,
                size,
                closed,
                moov_start: moov.start,
                moov: metadata,
                index,
                keys,
                prefixes: OnceLock::new(),
            })
        }

        #[cfg(test)]
        pub fn read(&self, start: usize, mut bytes: &mut [u8]) -> io::Result<()> {
            let end = start
                .checked_add(bytes.len())
                .ok_or_else(|| invalid("range outside movie"))?;
            self.write_range(start..end, &mut bytes)
        }

        pub fn write_range(&self, range: Range<usize>, out: &mut impl Write) -> io::Result<()> {
            let start = range.start;
            let end = range.end;
            if start > end || end > self.size {
                return Err(invalid("range outside movie"));
            }
            let send = |part, out: &mut dyn Write| {
                self.source
                    .stream(self.size, part, &self.closed, |pos, bytes| {
                        self.transform(pos, bytes)?;
                        out.write_all(bytes)
                    })
            };
            let lo = start.max(self.moov_start);
            let hi = end.min(self.moov_start + self.moov.len());
            if lo >= hi {
                return send(range, out);
            }
            send(start..lo, out)?;
            out.write_all(&self.moov[lo - self.moov_start..hi - self.moov_start])?;
            send(hi..end, out)
        }

        fn transform(&self, start: usize, bytes: &mut [u8]) -> io::Result<()> {
            let end = start + bytes.len();
            self.index.patch_headers(start, bytes);
            let first = self
                .index
                .spans
                .partition_point(|s| s.file.end as usize <= start);
            for span in self.index.spans[first..]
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
}
