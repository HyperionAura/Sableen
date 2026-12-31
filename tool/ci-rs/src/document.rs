use anyhow::{Context, Error, Result};
use nextjson::{NsonDeserialize, Number, Value, formats::Format};
use std::{fs, path::Path};

pub fn read<T: for<'de> NsonDeserialize<'de>>(
    path: impl AsRef<Path>,
    format: impl Format,
) -> Result<T> {
    let path = path.as_ref();
    let input = fs::read(path).with_context(|| format!("read {}", path.display()))?;
    format
        .decode(&input)
        .map_err(Error::msg)
        .with_context(|| format!("parse {}", path.display()))
}

pub fn field<'a>(value: &'a Value, key: &str) -> &'a Value {
    value.get(key).unwrap_or(&Value::Null)
}

pub fn unsigned(value: &Value) -> Option<u64> {
    // Integer fields reject floating-point tokens, including integral floats.
    match value.as_number()? {
        Number::F64(_) => None,
        number => number.as_u64(),
    }
}
