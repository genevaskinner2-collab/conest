//! Read-only personal history. Only fixed JSON paths in the explicitly
//! chosen, extracted data package are eligible. No directory enumeration,
//! archive extraction, media loading, account import or persistent index.
use super::discord::{created_at_ms, snowflake};
use serde::{
    Deserialize,
    de::{self, IgnoredAny, MapAccess, SeqAccess, Visitor},
};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    fmt,
    fs::{self, File},
    io::{BufReader, Read},
    path::{Component, Path, PathBuf},
};

const MAX_ACCOUNT: u64 = 8 * 1024 * 1024;
const MAX_INDEX: u64 = 4 * 1024 * 1024;
const MAX_CHANNEL: u64 = 32 * 1024 * 1024;
const PAGE: usize = 32;
const MAX_SERIALIZED: usize = 220 * 1024;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Error {
    Invalid,
    Owner,
    Limit,
    Unavailable,
}
type Result<T> = std::result::Result<T, Error>;

/// Directory and file types are checked before opening. In particular,
/// do not follow a link placed in an extracted folder.
fn check(path: &Path, directory: bool) -> Result<fs::Metadata> {
    let metadata = fs::symlink_metadata(path).map_err(|_| Error::Unavailable)?;
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        const REPARSE_POINT: u32 = 0x400;
        if metadata.file_attributes() & REPARSE_POINT != 0 {
            return Err(Error::Invalid);
        }
    }
    if if directory {
        !metadata.is_dir()
    } else {
        !metadata.is_file()
    } {
        return Err(Error::Invalid);
    }
    Ok(metadata)
}
fn selected(input: &Value) -> Result<PathBuf> {
    let path = Path::new(input["folder"].as_str().ok_or(Error::Invalid)?);
    if !path.is_absolute()
        || path.parent().is_none()
        || path.components().any(|c| matches!(c, Component::ParentDir))
    {
        return Err(Error::Invalid);
    }
    #[cfg(windows)]
    if !matches!(path.components().next(),Some(Component::Prefix(prefix)) if matches!(prefix.kind(), std::path::Prefix::Disk(_) | std::path::Prefix::VerbatimDisk(_)))
    {
        return Err(Error::Invalid);
    }
    check(path, true)?;
    Ok(path.to_owned())
}
fn folder(root: &Path, choices: [&str; 2]) -> Result<PathBuf> {
    for child in choices {
        let path = root.join(child);
        match check(&path, true) {
            Ok(_) => return Ok(path),
            Err(Error::Unavailable) => continue,
            Err(error) => return Err(error),
        }
    }
    Err(Error::Unavailable)
}
fn reader(path: PathBuf, limit: u64) -> Result<BufReader<std::io::Take<File>>> {
    let checked = check(&path, false)?;
    if checked.len() > limit {
        return Err(Error::Limit);
    }
    let file = File::open(path).map_err(|_| Error::Unavailable)?;
    let opened = file.metadata().map_err(|_| Error::Unavailable)?;
    if !opened.is_file() || opened.len() != checked.len() {
        return Err(Error::Invalid);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if checked.dev() != opened.dev() || checked.ino() != opened.ino() || opened.nlink() != 1 {
            return Err(Error::Invalid);
        }
    }
    Ok(BufReader::new(file.take(limit + 1)))
}

struct Id;
impl<'de> Visitor<'de> for Id {
    type Value = u64;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Discord ID")
    }
    fn visit_str<E: de::Error>(self, id: &str) -> std::result::Result<u64, E> {
        snowflake(id).ok_or_else(|| E::custom("Discord ID"))
    }
    fn visit_u64<E: de::Error>(self, id: u64) -> std::result::Result<u64, E> {
        (id != 0)
            .then_some(id)
            .ok_or_else(|| E::custom("Discord ID"))
    }
}
fn read_id<'de, D: serde::Deserializer<'de>>(d: D) -> std::result::Result<u64, D::Error> {
    d.deserialize_any(Id)
}

#[derive(Deserialize)]
struct Identity {
    #[serde(alias = "ID", deserialize_with = "read_id")]
    id: u64,
}
fn number(value: &Value) -> Option<u64> {
    value
        .as_u64()
        .filter(|n| *n > 0)
        .or_else(|| snowflake(value.as_str()?))
}
fn verify(root: &Path, owner: u64) -> Result<()> {
    // All unrecognized account fields are skipped by the deserializer.
    let path = folder(root, ["Account", "account"])?.join("user.json");
    let user: Identity =
        serde_json::from_reader(reader(path, MAX_ACCOUNT)?).map_err(|_| Error::Invalid)?;
    if user.id != owner {
        return Err(Error::Owner);
    }
    Ok(())
}

struct Attachments;
impl<'de> Visitor<'de> for Attachments {
    type Value = bool;
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("attachment reference")
    }
    fn visit_str<E: de::Error>(self, value: &str) -> std::result::Result<bool, E> {
        Ok(!value.trim().is_empty())
    }
    fn visit_unit<E: de::Error>(self) -> std::result::Result<bool, E> {
        Ok(false)
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut items: A) -> std::result::Result<bool, A::Error> {
        let mut present = false;
        while items.next_element::<IgnoredAny>()?.is_some() {
            present = true
        }
        Ok(present)
    }
}
fn attached<'de, D: serde::Deserializer<'de>>(d: D) -> std::result::Result<bool, D::Error> {
    d.deserialize_any(Attachments)
}

#[derive(Deserialize)]
struct Entry {
    #[serde(rename = "ID", alias = "id", deserialize_with = "read_id")]
    id: u64,
    #[serde(rename = "Contents", alias = "contents")]
    contents: String,
    #[serde(
        rename = "Attachments",
        alias = "attachments",
        default,
        deserialize_with = "attached"
    )]
    attachments: bool,
}

struct Row {
    text: String,
    attached: bool,
    truncated: bool,
}
struct Page<'a> {
    channel: Option<u64>,
    query: &'a str,
    before: Option<u64>,
    matches: BTreeMap<u64, Row>,
    more: bool,
    listed: bool,
}
impl Page<'_> {
    fn add(&mut self, id: u64, value: String, attached: bool) {
        if self.before.is_some_and(|from| id >= from)
            || (!self.query.is_empty()
                && !value.to_lowercase().contains(self.query)
                && !id.to_string().contains(self.query))
        {
            return;
        }
        let max = if self.channel.is_some() { 4096 } else { 256 };
        let mut chars = value
            .chars()
            .filter(|c| !c.is_control() || matches!(c, '\n' | '\t'));
        let text = chars.by_ref().take(max).collect();
        let row = Row {
            text,
            attached,
            truncated: chars.next().is_some(),
        };
        self.matches.insert(id, row);
        if self.matches.len() > PAGE {
            self.matches.pop_first();
            self.more = true;
        }
    }
    fn finish(self) -> Value {
        let mut rows = Vec::new();
        let mut bytes = 0;
        let mut more = self.more;
        for (id, row) in self.matches.into_iter().rev() {
            let item = json!({"id":id.to_string(),"text":row.text,"attached":row.attached,"truncated":row.truncated,"created":created_at_ms(&id.to_string())});
            bytes += serde_json::to_vec(&item).map_or(MAX_SERIALIZED, |v| v.len());
            if bytes > MAX_SERIALIZED {
                more = true;
                break;
            }
            rows.push(item);
        }
        let mut result = json!({"more":more});
        result["rows"] = Value::Array(rows);
        result
    }
}
/// Stream one transcript at a time. Even a many-thousand-row export
/// retains at most one page of displayable text.
impl<'de> Visitor<'de> for &mut Page<'_> {
    type Value = ();
    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Discord data package")
    }
    fn visit_map<A: MapAccess<'de>>(self, mut source: A) -> std::result::Result<(), A::Error> {
        while let Some(key) = source.next_key::<String>()? {
            let id = snowflake(&key).ok_or_else(|| de::Error::custom("channel"))?;
            if let Some(selected) = self.channel {
                self.listed |= selected == id;
                source.next_value::<IgnoredAny>()?;
            } else {
                let text = source.next_value::<Option<String>>()?.unwrap_or_default();
                self.add(id, text, false);
            }
        }
        Ok(())
    }
    fn visit_seq<A: SeqAccess<'de>>(self, mut source: A) -> std::result::Result<(), A::Error> {
        while let Some(entry) = source.next_element::<Entry>()? {
            self.add(entry.id, entry.contents, entry.attachments);
        }
        Ok(())
    }
}

fn optional_id(value: &Value) -> Result<Option<u64>> {
    if value.is_null() {
        return Ok(None);
    }
    number(value).map(Some).ok_or(Error::Invalid)
}

fn load(input: &Value) -> Result<Value> {
    use serde::Deserializer as _;
    let owner = number(&input["expected"]).ok_or(Error::Invalid)?;
    let channel = optional_id(&input["channel"])?;
    let before = optional_id(&input["before"])?;
    let query = input["query"].as_str().ok_or(Error::Invalid)?.trim();
    if query.len() > 1024 {
        return Err(Error::Limit);
    }
    let root = selected(input)?;
    verify(&root, owner)?;
    let messages = folder(&root, ["Messages", "messages"])?;
    let query = query.to_lowercase();
    let mut page = Page {
        channel,
        before,
        query: &query,
        matches: BTreeMap::new(),
        more: false,
        listed: false,
    };
    let mut index =
        serde_json::Deserializer::from_reader(reader(messages.join("index.json"), MAX_INDEX)?);
    index
        .deserialize_map(&mut page)
        .and_then(|_| index.end())
        .map_err(|_| Error::Invalid)?;
    if let Some(id) = channel {
        if !page.listed {
            return Err(Error::Invalid);
        }
        let path = folder(&messages, [&format!("c{id}"), &id.to_string()])?.join("messages.json");
        let mut stream = serde_json::Deserializer::from_reader(reader(path, MAX_CHANNEL)?);
        stream
            .deserialize_seq(&mut page)
            .and_then(|_| stream.end())
            .map_err(|_| Error::Invalid)?;
    }
    verify(&root, owner)?;
    let mut result = page.finish();
    result["owner"] = json!(owner.to_string());
    result["channel"] = json!(channel.map(|id| id.to_string()));
    Ok(result)
}

pub(super) fn project(input: &Value) -> Option<Value> {
    Some(load(input).unwrap_or_else(|error|json!({"error":match error{
        Error::Owner=>"account", Error::Limit=>"large",Error::Invalid=>"format", Error::Unavailable=>"unavailable",
    }})))
}

#[cfg(test)]
mod tests {
    use super::*;
    struct Example(PathBuf);
    impl Drop for Example {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
    impl Example {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!(
                "discord-history-{}-{}",
                std::process::id(),
                std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_nanos()
            ));
            fs::create_dir(&path).unwrap();
            let root = Self(path.canonicalize().unwrap());
            fs::create_dir(root.0.join("Account")).unwrap();
            fs::create_dir_all(root.0.join("Messages/c10")).unwrap();
            fs::write(
                root.0.join("Account/user.json"),
                json!({"id":"1","email":"unused","secret":42}).to_string(),
            )
            .unwrap();
            fs::write(
                root.0.join("Messages/index.json"),
                json!({"10":"Oak","12":null}).to_string(),
            )
            .unwrap();
            root
        }
        fn input(&self) -> Value {
            json!({"folder":self.0,"expected":"1","query":""})
        }
        fn messages(&self) -> PathBuf {
            self.0.join("Messages/c10/messages.json")
        }
    }
    #[test]
    fn read_only_matching_senders_and_listed_channels() {
        let sample = Example::new();
        let mut input = sample.input();
        let result = load(&input).unwrap();
        assert_eq!(result["rows"][0]["id"], "12");
        assert_eq!(result["rows"][1]["text"], "Oak");
        assert!(!result.to_string().contains("unused"));
        input["expected"] = json!("2");
        assert_eq!(load(&input), Err(Error::Owner));
        input["expected"] = json!("1");
        for bad in ["../secret", "13", ""] {
            input["channel"] = json!(bad);
            assert_eq!(load(&input), Err(Error::Invalid));
        }
    }
    #[test]
    fn out_of_order_transcript_pages_and_search_exclude_links() {
        let sample = Example::new();
        let mut input = sample.input();
        input["channel"] = json!("10");
        let body=(1..=68).map(|id|json!({"ID":id,"Contents":format!("Hello {id}"),"Attachments":"https://example.test/hidden"})).collect::<Vec<_>>();
        fs::write(sample.messages(), json!(body).to_string()).unwrap();
        let result = load(&input).unwrap();
        assert_eq!(result["more"], true);
        assert_eq!(result["rows"][0]["text"], "Hello 68");
        assert_eq!(result["rows"][31]["id"], "37");
        assert_eq!(result["rows"][0]["attached"], true);
        assert!(!result.to_string().contains("hidden"));
        input["before"] = json!("37");
        input["query"] = json!("ELLO 3");
        let result = load(&input).unwrap();
        assert_eq!(result["rows"][0]["id"], "36");
        assert_eq!(result["rows"].as_array().unwrap().len(), 8);
        assert_eq!(result["more"], false);
    }
    #[test]
    fn malformed_or_oversized_transcripts_have_no_partial_output() {
        let sample = Example::new();
        let mut input = sample.input();
        input["channel"] = json!("10");
        fs::write(sample.messages(), b"[{}").unwrap();
        assert_eq!(load(&input), Err(Error::Invalid));
        File::create(sample.messages())
            .unwrap()
            .set_len(MAX_CHANNEL + 1)
            .unwrap();
        assert_eq!(load(&input), Err(Error::Limit));
    }
    #[cfg(unix)]
    #[test]
    fn refuse_links_and_shared_files() {
        let sample = Example::new();
        let mut input = sample.input();
        input["channel"] = json!("10");
        let other = sample.0.join("other");
        fs::write(&other, b"[]").unwrap();
        std::os::unix::fs::symlink(&other, sample.messages()).unwrap();
        assert_eq!(load(&input), Err(Error::Invalid));
        fs::remove_file(sample.messages()).unwrap();
        fs::hard_link(&other, sample.messages()).unwrap();
        assert_eq!(load(&input), Err(Error::Invalid));
    }
}
