//! Encode one plain message in the deployed field order. The host supplies
//! already formatted dates and enum names. No plaintext survives the call.

pub const MAX_INPUT: usize = 32_768;
pub const MAX_OUTPUT: usize = 256 * 1024;
const ABSENT: u16 = u16::MAX;
const SYNC: u16 = 16;

struct Input<'a>(&'a [u16]);

impl<'a> Input<'a> {
    fn number(&mut self) -> Option<u16> {
        let (first, rest) = self.0.split_first()?;
        self.0 = rest;
        Some(*first)
    }

    fn field(&mut self) -> Option<Option<&'a [u16]>> {
        let length = self.number()?;
        if length == ABSENT {
            return Some(None);
        }
        let (field, rest) = self.0.split_at_checked(length as usize)?;
        self.0 = rest;
        Some(Some(field))
    }
}

struct Json<'a> {
    bytes: &'a mut [u8],
    used: usize,
}

impl Json<'_> {
    fn raw(&mut self, data: &[u8]) -> Option<()> {
        let end = self.used + data.len();
        self.bytes.get_mut(self.used..end)?.copy_from_slice(data);
        self.used = end;
        Some(())
    }

    fn escape(&mut self, code: u16) -> Option<()> {
        let hex = b"0123456789abcdef";
        self.raw(&[
            b'\\',
            b'u',
            hex[usize::from(code >> 12)],
            hex[usize::from((code >> 8) & 15)],
            hex[usize::from((code >> 4) & 15)],
            hex[usize::from(code & 15)],
        ])
    }

    fn string(&mut self, units: &[u16]) -> Option<()> {
        self.raw(b"\"")?;
        for scalar in char::decode_utf16(units.iter().copied()) {
            match scalar {
                Err(bad) => self.escape(bad.unpaired_surrogate())?,
                Ok('"') => self.raw(b"\\\"")?,
                Ok('\\') => self.raw(b"\\\\")?,
                Ok('\u{8}') => self.raw(b"\\b")?,
                Ok('\u{c}') => self.raw(b"\\f")?,
                Ok('\n') => self.raw(b"\\n")?,
                Ok('\r') => self.raw(b"\\r")?,
                Ok('\t') => self.raw(b"\\t")?,
                Ok(c) if c < ' ' => self.escape(c as u16)?,
                Ok(c) => self.raw(c.encode_utf8(&mut [0; 4]).as_bytes())?,
            }
        }
        self.raw(b"\"")
    }

    fn key(&mut self, name: &[u8]) -> Option<()> {
        if self.used != 0 && self.bytes[self.used - 1] != b'{' {
            self.raw(b",")?;
        }
        self.raw(b"\"")?;
        self.raw(name)?;
        self.raw(b"\":")
    }

    fn flag(&mut self, name: &[u8], value: bool) -> Option<()> {
        self.key(name)?;
        self.raw(if value { b"true" } else { b"false" })
    }

    fn required(&mut self, input: &mut Input<'_>, name: &[u8]) -> Option<()> {
        self.key(name)?;
        self.string(input.field()??)
    }

    fn nullable(&mut self, input: &mut Input<'_>, name: &[u8]) -> Option<()> {
        self.key(name)?;
        match input.field()? {
            Some(text) => self.string(text),
            None => self.raw(b"null"),
        }
    }

    fn optional(&mut self, input: &mut Input<'_>, name: &[u8]) -> Option<()> {
        if let Some(text) = input.field()? {
            self.key(name)?;
            self.string(text)?;
        }
        Some(())
    }

    fn integer(&mut self, input: &mut Input<'_>, name: &[u8]) -> Option<()> {
        if let Some(text) = input.field()? {
            let digits = text.strip_prefix(&[45]).unwrap_or(text);
            if digits.is_empty()
                || text.len() > 20
                || (digits.len() > 1 && digits[0] == 48)
                || !digits.iter().all(|d| (48..=57).contains(d))
            {
                return None;
            }
            self.key(name)?;
            for byte in text {
                self.raw(&[*byte as u8])?;
            }
        }
        Some(())
    }

    fn map(&mut self, input: &mut Input<'_>, name: &[u8], required: bool) -> Option<()> {
        let count = input.number()?;
        if count > 256 {
            return None;
        }
        if count == 0 && !required {
            return Some(());
        }
        self.key(name)?;
        self.raw(b"{")?;
        for i in 0..count {
            if i != 0 {
                self.raw(b",")?;
            }
            self.string(input.field()??)?;
            self.raw(b":")?;
            self.string(input.field()??)?;
        }
        self.raw(b"}")
    }

    fn traces(&mut self, input: &mut Input<'_>) -> Option<()> {
        let count = input.number()?;
        if count == 0 {
            return Some(());
        }
        if count > 64 {
            return None;
        }
        self.key(b"routeTrace")?;
        self.raw(b"[")?;
        for i in 0..count {
            if i != 0 {
                self.raw(b",")?;
            }
            self.raw(b"{")?;
            self.required(input, b"route")?;
            self.required(input, b"mark")?;
            self.required(input, b"at")?;
            self.optional(input, b"signedAt")?;
            self.optional(input, b"observedAt")?;
            self.optional(input, b"receiptDeviceId")?;
            self.optional(input, b"deviceId")?;
            self.integer(input, b"bytes")?;
            self.raw(b"}")?;
        }
        self.raw(b"]")
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Encoded {
    pub bytes: usize,
    /// UTF-8 bytes consumed when this JSON is itself a history page string.
    pub quoted_bytes: usize,
}

pub fn encode(units: &[u16], output: &mut [u8]) -> Option<Encoded> {
    if units.len() > MAX_INPUT || output.len() > MAX_OUTPUT {
        return None;
    }
    let mut input = Input(units);
    let flags = input.number()?;
    if flags >= 32 {
        return None;
    }
    let mut json = Json {
        bytes: output,
        used: 0,
    };
    json.raw(b"{")?;
    json.required(&mut input, b"id")?;
    json.required(&mut input, b"conversationId")?;
    json.required(&mut input, b"senderDeviceId")?;
    json.required(&mut input, b"recipientDeviceId")?;
    json.required(&mut input, b"body")?;
    json.flag(b"outbound", flags & 1 != 0)?;
    json.required(&mut input, b"state")?;
    json.required(&mut input, b"createdAt")?;
    json.nullable(&mut input, b"senderDisplayName")?;
    json.flag(b"untrusted", flags & 2 != 0)?;
    json.nullable(&mut input, b"editedAt")?;
    if let Some(stamp) = input.field()?
        && flags & SYNC == 0
    {
        json.key(b"editClock")?;
        json.string(stamp)?;
    }
    json.optional(&mut input, b"receivedAt")?;
    if flags & 4 != 0 {
        json.flag(b"deleted", true)?;
    }
    json.nullable(&mut input, b"replyToMessageId")?;
    json.nullable(&mut input, b"replySnippet")?;
    json.nullable(&mut input, b"replySenderDeviceId")?;
    json.nullable(&mut input, b"replySenderDisplayName")?;
    json.integer(&mut input, b"groupHistoryLamport")?;
    json.optional(&mut input, b"groupHistoryAuthorDeviceId")?;
    json.integer(&mut input, b"groupHistorySequence")?;
    json.optional(&mut input, b"groupHistoryEventId")?;
    if flags & 8 != 0 {
        json.flag(b"groupHistoryClaimed", true)?;
    }
    json.optional(&mut input, b"albumId")?;
    json.optional(&mut input, b"transportKind")?;
    json.optional(&mut input, b"transportPath")?;
    json.optional(&mut input, b"transportDetail")?;
    json.optional(&mut input, b"route")?;
    json.map(&mut input, b"recipientStates", true)?;
    json.traces(&mut input)?;
    json.map(&mut input, b"recipientReadAt", false)?;
    if !input.0.is_empty() {
        return None;
    }
    json.raw(b"}")?;
    let escapes = json.bytes[..json.used]
        .iter()
        .filter(|&&c| c == b'"' || c == b'\\')
        .count();
    Some(Encoded {
        bytes: json.used,
        quoted_bytes: json.used + escapes + 2,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn field(input: &mut Vec<u16>, value: &str) {
        input.push(value.encode_utf16().count() as u16);
        input.extend(value.encode_utf16());
    }

    fn sample() -> Vec<u16> {
        let mut input = vec![1];
        for value in ["id", "conversation", "from", "to", "body", "pending", "at"] {
            field(&mut input, value);
        }
        input.extend([ABSENT; 2]);
        field(&mut input, "17|private");
        input.extend([ABSENT; 14]);
        input.extend([0, 0, 0]);
        input
    }

    #[test]
    fn deployed_quotes_and_unpaired_surrogates_survive_byte_for_byte() {
        let mut buffer = [0; 128];
        let mut json = Json {
            bytes: &mut buffer,
            used: 0,
        };
        json.string(&[
            34, 92, 0, 10, 9, 13, 8, 12, 31, 0xd83d, 0xde80, 0xdfff, 0xd800,
        ])
        .unwrap();
        assert_eq!(
            std::str::from_utf8(&json.bytes[..json.used]).unwrap(),
            r#""\"\\\u0000\n\t\r\b\f\u001f🚀\udfff\ud800""#
        );
    }

    #[test]
    fn sync_never_emits_an_edit_clock_and_sparse_input_cannot_partially_publish() {
        let mut input = sample();
        let mut output = [0; 1024];
        let row = encode(&input, &mut output).unwrap();
        assert!(
            std::str::from_utf8(&output[..row.bytes])
                .unwrap()
                .contains("\"editClock\":\"17|private\"")
        );
        input[0] |= SYNC;
        let row = encode(&input, &mut output).unwrap();
        let wire = std::str::from_utf8(&output[..row.bytes]).unwrap();
        assert!(!wire.contains("private") && !wire.contains("editClock"));
        assert!(row.quoted_bytes > row.bytes + 2);
        for n in 0..input.len() {
            assert_eq!(encode(&input[..n], &mut output), None);
        }
        assert_eq!(encode(&input, &mut output[..row.bytes - 1]), None);
        input.push(1);
        assert_eq!(encode(&input, &mut output), None);
    }
}
