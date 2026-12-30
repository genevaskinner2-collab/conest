//! Explicit text posts through a user-created incoming webhook. See
//! https://docs.discord.com/developers/topics/oauth2#webhooks and
//! https://docs.discord.com/developers/resources/webhook#execute-webhook.
//! No ordinary OAuth scope grants a standalone personal message inbox.
//! Never accept caller-supplied webhook URLs, tokens or identities.
use super::{
    Error, Exchange, Grant, JsonReply, ME, Transport, Value, ascii, automated, discord, header,
    json, reqwest, send_bounded,
};
use std::time::Instant;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Action {
    Authorize,
    Send,
    Reactions,
    Edit,
    Delete,
    Remove,
}

impl Action {
    pub(super) fn parse(path: &str) -> Option<Self> {
        match path {
            "channelAuthorize" => Some(Self::Authorize),
            "channelSend" => Some(Self::Send),
            "channelReactions" => Some(Self::Reactions),
            "channelEditPost" => Some(Self::Edit),
            "channelDeletePost" => Some(Self::Delete),
            "channelRemove" => Some(Self::Remove),
            _ => None,
        }
    }
}

/// One session-only destination. Neither the personal access token nor
/// its refresh token is retained from the channel authorization.
pub(super) struct Channel {
    owner: String,
    application: String,
    guild: String,
    channel: String,
    id: String,
    name: String,
    token: String,
    posts: discord::ChannelPosts,
}

fn id(value: &Value) -> Option<String> {
    let text = value.as_str()?;
    discord::snowflake(text)?;
    Some(text.to_owned())
}

impl Channel {
    fn new(grant: &Grant, response: &Value) -> Option<Self> {
        let hook = &response["webhook"];
        discord::channel_consent(
            &grant.application,
            response["token_type"].as_str()?,
            response["scope"].as_str()?,
            response["expires_in"].as_u64()?,
            hook["type"].as_u64()?,
            hook["application_id"].as_str()?,
        )?;
        let token = hook["token"].as_str()?;
        let guild = id(&hook["guild_id"])?;
        if !grant.guilds.contains(&guild)
            || !(1..=512).contains(&token.len())
            || !token
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
        {
            return None;
        }
        Some(Self {
            owner: grant.expected.clone()?,
            application: grant.application.clone(),
            guild,
            channel: id(&hook["channel_id"])?,
            id: id(&hook["id"])?,
            name: discord::label(hook["name"].as_str()?)?.to_owned(),
            token: token.to_owned(),
            posts: discord::ChannelPosts::default(),
        })
    }

    fn belongs_to(&self, grant: &Grant) -> bool {
        grant.expected.as_ref() == Some(&self.owner)
            && grant.application == self.application
            && grant.guilds.contains(&self.guild)
    }

    fn view(&self) -> Value {
        json!({"owner":self.owner, "guild":self.guild, "channel":self.channel,
               "hook":self.id, "name":self.name})
    }

    fn endpoint(&self) -> String {
        format!(
            "https://discord.com/api/v10/webhooks/{}/{}",
            self.id, self.token
        )
    }

    fn unchanged(&self, response: &Value) -> bool {
        response["type"] == 1
            && response["application_id"] == self.application
            && response["guild_id"] == self.guild
            && response["channel_id"] == self.channel
            && response["id"] == self.id
            && response["name"].as_str().map(str::trim) == Some(&self.name)
    }

    fn message(&self, response: &Value) -> Option<String> {
        if response["channel_id"] != self.channel || response["webhook_id"] != self.id {
            return None;
        }
        id(&response["id"])
    }

    fn plain_text(response: &Value) -> Option<(&str, Option<&str>)> {
        if ["attachments", "embeds", "components"].iter().any(|key| {
            response
                .get(key)
                .is_some_and(|field| !field.as_array().is_some_and(Vec::is_empty))
        }) || !response["poll"].is_null()
        {
            return None;
        }
        let edited = match &response["edited_timestamp"] {
            Value::Null => None,
            Value::String(stamp) => Some(stamp.as_str()),
            _ => return None,
        };
        Some((response["content"].as_str()?, edited))
    }

    fn confirms(&self, response: &Value, message: &str, revision: u64) -> bool {
        self.message(response).as_deref() == Some(message)
            && self
                .posts
                .reviewed(message, revision)
                .is_some_and(|expected| Self::plain_text(response) == Some(expected))
    }

    fn confirmation(
        &mut self,
        response: &Value,
        submitted: &str,
        expected: Option<(&str, u64)>,
    ) -> Option<Value> {
        let message = self.message(response)?;
        if let Some((id, revision)) = expected {
            if id != message {
                return None;
            }
            self.posts.retire(id, revision);
        }
        let mut reply = json!({"message":message});
        // A valid send receipt may omit or normalize the text. Do not
        // grant edit/delete access to a version the user hasn't reviewed.
        if let Some((text, stamp)) = Self::plain_text(response)
            && text == submitted
            && let Some((revision, expired)) = self.posts.confirm(&message, text, stamp)
        {
            reply["revision"] = json!(revision);
            if let Some(id) = expired {
                reply["expired"] = Value::String(id);
            }
        }
        Some(reply)
    }
}

impl Transport {
    /// Local release has no provider request, including when a browser
    /// result arrives after cancellation. Leave the login and every
    /// provider retry deadline untouched even if the grant has expired.
    pub(super) fn forget_channel(&mut self, input: &Value) -> Result<Value, Error> {
        let channel = self.channel.as_ref().ok_or(Error::Channel("changed"))?;
        if input.as_object().map(|map| map.len()) != Some(3)
            || input["owner"] != channel.owner
            || input["target"] != channel.view()
            || !self
                .grant
                .as_ref()
                .is_some_and(|grant| channel.belongs_to(grant))
        {
            return Err(Error::Invalid);
        }
        self.channel = None;
        Ok(json!({"forgotten":true}))
    }

    pub(super) fn retire_missing_channel(&mut self) {
        if let Some(channel) = &self.channel
            && !self
                .grant
                .as_ref()
                .is_some_and(|grant| channel.belongs_to(grant))
        {
            self.channel = None;
        }
    }

    fn posting_grant(&self, owner: &str) -> Result<&Grant, Error> {
        let login = self.grant.as_ref().ok_or(Error::Invalid)?;
        if !login.identified || login.opening.is_some() || login.expected.as_deref() != Some(owner)
        {
            return Err(Error::Invalid);
        }
        if login.expired(Instant::now()) {
            return Err(Error::Refused(discord::Failure::Expired));
        }
        Ok(login)
    }

    pub(super) async fn channel_action(
        &mut self,
        action: Action,
        input: &Value,
    ) -> Result<Value, Error> {
        self.run_channel_action(action, input, &mut |request| send_bounded(request, true))
            .await
    }

    async fn run_channel_action<F, Fut>(
        &mut self,
        action: Action,
        input: &Value,
        send: &mut F,
    ) -> Result<Value, Error>
    where
        F: FnMut(reqwest::RequestBuilder) -> Fut,
        Fut: Future<Output = Result<JsonReply, Error>>,
    {
        let owner = input["owner"].as_str().ok_or(Error::Invalid)?;
        self.posting_grant(owner)?;
        let client = self.client()?;
        let input_len = input.as_object().ok_or(Error::Invalid)?.len();
        if action == Action::Authorize {
            let code = Exchange::parse(input, None).ok_or(Error::Invalid)?;
            if self.channel.is_some()
                || code.expected.is_some()
                || code.connections
                || code.application != self.posting_grant(owner)?.application
                || input_len != 4
            {
                return Err(Error::Invalid);
            }
            let request = client
                .post("https://discord.com/api/oauth2/token")
                .header(header::CONTENT_TYPE, "application/x-www-form-urlencoded")
                .body(code.body);
            let result = send(request).await?;
            let response = self.channel_response(result, Step::Authorize)?;
            let channel = Channel::new(self.posting_grant(owner)?, &response)
                .ok_or(Error::Channel("consent"))?;
            let access = response["access_token"]
                .as_str()
                .filter(|v| ascii(v, 4096))
                .ok_or(Error::Channel("consent"))?;
            let result = send(
                client
                    .get(format!("https://discord.com{ME}"))
                    .bearer_auth(access),
            )
            .await?;
            let person = self.channel_response(result, Step::Identify)?;
            self.posting_grant(owner)?;
            if person["id"] != owner || automated(&person) {
                return Err(Error::Channel("consent"));
            }
            let view = channel.view();
            self.channel = Some(channel);
            return Ok(view);
        }

        let channel = self.channel.as_ref().ok_or(Error::Channel("changed"))?;
        let fields = match action {
            Action::Send => 4,
            Action::Edit => 6,
            Action::Delete | Action::Reactions => 5,
            Action::Remove => 3,
            Action::Authorize => unreachable!(),
        };
        if !channel.belongs_to(self.posting_grant(owner)?)
            || input["target"] != channel.view()
            || input_len != fields
        {
            return Err(Error::Invalid);
        }
        let post = if matches!(action, Action::Edit | Action::Delete | Action::Reactions) {
            let id = input["message"].as_str().ok_or(Error::Invalid)?;
            let revision = input["revision"].as_u64().ok_or(Error::Invalid)?;
            let (prior, _) = channel
                .posts
                .reviewed(id, revision)
                .ok_or(Error::Channel("postChanged"))?;
            if action == Action::Edit && input["text"].as_str() == Some(prior) {
                return Err(Error::Channel("text"));
            }
            Some((id, revision))
        } else {
            None
        };
        let message_url = post.map(|(id, _)| format!("{}/messages/{id}", channel.endpoint()));
        let review = message_url.as_deref().map(|url| client.get(url));
        let text = input["text"].as_str().unwrap_or_default();
        let write = match action {
            Action::Send | Action::Edit => {
                if !discord::valid_channel_text(text) {
                    return Err(Error::Channel("text"));
                }
                let request = if action == Action::Send {
                    client.post(format!("{}?wait=true", channel.endpoint()))
                } else {
                    client.patch(message_url.as_deref().ok_or(Error::Invalid)?)
                };
                Some(text_request(request, text))
            }
            Action::Reactions => None,
            Action::Delete => Some(client.delete(message_url.as_deref().ok_or(Error::Invalid)?)),
            Action::Remove => Some(client.delete(channel.endpoint())),
            Action::Authorize => unreachable!(),
        };

        // A webhook credential can remain valid after the authorizing user
        // leaves. Require a live membership, then re-read the exact hook to
        // catch a move or rename before reading or changing a post.
        let membership = format!("{ME}/guilds/{}/member", channel.guild);
        let hook = client.get(channel.endpoint());
        let grant = self.posting_grant(owner)?;
        let route = grant.route(&membership).ok_or(Error::Invalid)?;
        let mut result = send(
            client
                .get(format!("https://discord.com{route}"))
                .bearer_auth(&grant.bearer),
        )
        .await?;
        let server_date = result.date.take();
        let member = self.channel_response(result, Step::Member)?;
        if member["user"]["id"] != owner
            || automated(&member["user"])
            || !matches!(member.get("pending"), None | Some(Value::Bool(false)))
            || matches!(action, Action::Send | Action::Edit)
                && !timeout_clear(
                    &member["communication_disabled_until"],
                    server_date.as_ref(),
                )
        {
            return Err(Error::Channel("member"));
        }
        self.posting_grant(owner)?;
        let result = send(hook).await?;
        let current = self.channel_response(result, Step::Inspect)?;
        if !self.channel.as_ref().is_some_and(|c| c.unchanged(&current)) {
            self.channel = None;
            return Err(Error::Channel("changed"));
        }
        self.posting_grant(owner)?;
        // The webhook may have been used elsewhere. Never overwrite or
        // delete changed text, files, embeds or an unknown post. Discord
        // offers no conditional PATCH, so keep this the last read.
        if let (Some((id, revision)), Some(request)) = (post, review) {
            let result = send(request)
                .await
                .map_err(|_| Error::Channel("inspection"))?;
            let current = self.channel_response(result, Step::Review)?;
            let channel = self.channel.as_mut().ok_or(Error::Channel("changed"))?;
            if !channel.confirms(&current, id, revision) {
                channel.posts.retire(id, revision);
                return Err(Error::Channel("postChanged"));
            }
            self.posting_grant(owner)?;
            if action == Action::Reactions {
                return reactions(id, revision, &current).ok_or(Error::Channel("inspection"));
            }
        }
        let result = send(write.ok_or(Error::Invalid)?)
            .await
            .map_err(|_| Error::Channel("unconfirmed"))?;
        if action == Action::Remove {
            self.channel_response(result, Step::Remove)?;
            self.channel = None;
            return Ok(json!({"removed":true}));
        }
        if let Some((id, revision)) = post {
            if result.status == 404 {
                if let Some(channel) = &mut self.channel {
                    channel.posts.retire(id, revision);
                }
                return Err(Error::Channel("postChanged"));
            }
            if action == Action::Delete {
                self.channel_response(result, Step::Remove)?;
                let channel = self.channel.as_mut().ok_or(Error::Channel("changed"))?;
                channel.posts.retire(id, revision);
                return Ok(json!({"deleted":id}));
            }
        }
        let result = self.channel_response(result, Step::Post)?;
        self.channel
            .as_mut()
            .and_then(|c| c.confirmation(&result, text, post))
            .ok_or(Error::Channel("unconfirmed"))
    }

    fn channel_response(
        &mut self,
        JsonReply {
            status,
            retry,
            bytes,
            ..
        }: JsonReply,
        step: Step,
    ) -> Result<Value, Error> {
        if status == 429 {
            return Err(Error::Refused(self.failure(status, false, retry, &bytes)));
        }
        if step == Step::Member && status == 401 {
            self.grant = None;
            self.channel = None;
            return Err(Error::Refused(discord::Failure::Expired));
        }
        if step == Step::Review && status == 404 {
            return Ok(Value::Null);
        }
        if matches!(
            step,
            Step::Inspect | Step::Post | Step::Remove | Step::Review
        ) && matches!(status, 401 | 404)
        {
            self.channel = None;
            return Err(Error::Channel("changed"));
        }
        if step == Step::Remove && status == 204 {
            return Ok(Value::Null);
        }
        let issue = match step {
            Step::Authorize | Step::Identify => "consent",
            Step::Member => "member",
            Step::Inspect | Step::Review => "inspection",
            Step::Post | Step::Remove => "unconfirmed",
        };
        if status != 200 || step == Step::Remove {
            return Err(Error::Channel(issue));
        }
        serde_json::from_slice(&bytes).map_err(|_| Error::Channel(issue))
    }
}

/// Discord can retain a past timeout on a guild member. Compare against
/// the same authenticated response's Date, never a caller or device clock.
/// https://docs.discord.com/developers/resources/guild#guild-member-object
fn timeout_clear(until: &Value, date: Option<&header::HeaderValue>) -> bool {
    if until.is_null() {
        return true;
    }
    let Some(until) = until.as_str().filter(|value| value.len() <= 64) else {
        return false;
    };
    let Some(date) = date
        .and_then(|v| v.to_str().ok())
        .filter(|v| v.len() == 29 && v.ends_with(" GMT"))
    else {
        return false;
    };
    let Ok(now) = chrono::DateTime::parse_from_rfc2822(date) else {
        return false;
    };
    chrono::DateTime::parse_from_rfc3339(until).is_ok_and(|deadline| deadline < now)
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Step {
    Authorize,
    Identify,
    Member,
    Inspect,
    Review,
    Post,
    Remove,
}

/// Get Webhook Message may include aggregate reactions. Never ask for
/// the users behind them or expose the raw response to the client.
fn reactions(id: &str, revision: u64, message: &Value) -> Option<Value> {
    let rows = match message.get("reactions") {
        None => &[][..],
        Some(Value::Array(rows)) if rows.len() <= 64 => rows.as_slice(),
        _ => return None,
    };
    let mut result = Vec::with_capacity(rows.len());
    for row in rows {
        let emoji = &row["emoji"];
        let custom = match &emoji["id"] {
            Value::Null => None,
            value => Some(value.as_str()?),
        };
        let name = match &emoji["name"] {
            Value::Null => None,
            value => Some(value.as_str()?),
        };
        let (name, count) = discord::channel_reaction(custom, name, row["count"].as_u64()?)?;
        result.push(json!({"name":name, "custom":custom.is_some(), "count":count}));
    }
    let mut reply = json!({"message":id,"revision":revision});
    reply["reactions"] = Value::Array(result);
    Some(reply)
}

fn text_request(request: reqwest::RequestBuilder, text: &str) -> reqwest::RequestBuilder {
    // No overrides of name, avatar, thread, files or mentions. Suppress
    // rich previews and require Discord's acknowledgement of persistence.
    request
        .header(header::CONTENT_TYPE, "application/json")
        .body(json!({"content":text, "allowed_mentions":{"parse":[]}, "flags":4}).to_string())
}

#[cfg(test)]
mod tests {
    use super::super::{GUILDS, REDIRECT, RUNTIME};
    use super::*;
    use std::{future::ready, time::Duration};

    const APP: &str = "100000000000000001";

    fn signed_in() -> Transport {
        Transport {
            grant: Some(Grant {
                application: APP.into(),
                connections: true,
                bearer: "directory-only".into(),
                expires: Instant::now() + Duration::from_secs(60),
                opening: None,
                expected: Some("42".into()),
                identified: true,
                guilds: ["53".into()].into(),
            }),
            ..Default::default()
        }
    }

    fn consent() -> Value {
        json!({"path":"channelAuthorize", "owner":"42", "connections":false,
            "form":{"grant_type":"authorization_code","client_id":APP,
            "redirect_uri":REDIRECT,"code":"code","code_verifier":"v".repeat(43)}})
    }

    fn issued() -> Value {
        json!({"access_token":"identify-once","refresh_token":"unused",
            "token_type":"Bearer","expires_in":900,"scope":"identify webhook.incoming",
            "webhook": {"type":1,"id":"61","guild_id":"53","channel_id":"71",
                "application_id":APP,"name":"Publisher","token":"synthetic_hook",
                "url":"https://example.invalid/ignore"}})
    }

    fn member() -> Value {
        json!({"user":{"id":"42"},"pending":false})
    }

    fn run(
        transport: &mut Transport,
        input: &Value,
        responses: Vec<(u16, Value)>,
    ) -> (Result<Value, Value>, Vec<reqwest::Request>) {
        let mut requests = Vec::new();
        let mut responses = responses.into_iter();
        let action = Action::parse(input["path"].as_str().unwrap()).unwrap();
        let result = RUNTIME
            .as_ref()
            .unwrap()
            .block_on(transport.run_channel_action(action, input, &mut |request| {
                requests.push(request.build().unwrap());
                let (status, data) = responses.next().expect("unexpected HTTP call");
                ready(Ok(JsonReply {
                    status,
                    retry: None,
                    bytes: data.to_string().into_bytes(),
                    date: Some(header::HeaderValue::from_static(
                        "Tue, 02 Jan 2024 10:00:00 GMT",
                    )),
                }))
            }));
        assert!(responses.next().is_none(), "missing HTTP call");
        (result.map_err(|e| e.reply()), requests)
    }

    fn connected() -> (Transport, Value) {
        let mut transport = signed_in();
        let (reply, requests) = run(
            &mut transport,
            &consent(),
            vec![(200, issued()), (200, json!({"id":"42"}))],
        );
        let destination = reply.unwrap();
        assert_eq!(
            destination,
            json!({"owner":"42","guild":"53","channel":"71","hook":"61","name":"Publisher"})
        );
        assert_eq!(requests[0].method(), reqwest::Method::POST);
        assert_eq!(
            requests[0].url().as_str(),
            "https://discord.com/api/oauth2/token"
        );
        assert!(!requests[0].headers().contains_key(header::AUTHORIZATION));
        assert_eq!(requests[1].method(), reqwest::Method::GET);
        assert_eq!(requests[1].url().path(), ME);
        assert_eq!(
            requests[1].headers()[header::AUTHORIZATION],
            "Bearer identify-once"
        );
        assert_eq!(transport.grant.as_ref().unwrap().bearer, "directory-only");
        (
            transport,
            json!({"path":"channelSend","owner":"42","target":destination,"text":" @everyone <@123> "}),
        )
    }

    #[test]
    fn posts_only_the_reviewed_text_with_no_mentions_and_waits_for_a_bound_receipt() {
        let (mut transport, input) = connected();
        let mut hook = issued()["webhook"].take();
        hook.as_object_mut().unwrap().remove("token");
        let (reply, requests) = run(
            &mut transport,
            &input,
            vec![
                (200, member()),
                (200, hook),
                (
                    200,
                    json!({"channel_id":"71","webhook_id":"61","id":"88","token":"ignore"}),
                ),
            ],
        );
        assert_eq!(reply.unwrap(), json!({"message":"88"}));
        assert_eq!(requests.len(), 3);
        assert_eq!(requests[0].method(), reqwest::Method::GET);
        assert_eq!(
            requests[0].url().path(),
            "/api/v10/users/@me/guilds/53/member"
        );
        assert_eq!(
            requests[0].headers()[header::AUTHORIZATION],
            "Bearer directory-only"
        );
        assert_eq!(requests[1].method(), reqwest::Method::GET);
        assert_eq!(requests[2].method(), reqwest::Method::POST);
        for request in &requests[1..] {
            assert_eq!(request.url().host_str(), Some("discord.com"));
            assert_eq!(request.url().path(), "/api/v10/webhooks/61/synthetic_hook");
            assert!(!request.headers().contains_key(header::AUTHORIZATION));
            assert!(!request.headers().contains_key(header::COOKIE));
        }
        assert_eq!(requests[2].url().query(), Some("wait=true"));
        let body: Value =
            serde_json::from_slice(requests[2].body().unwrap().as_bytes().unwrap()).unwrap();
        assert_eq!(
            body,
            json!({"content":" @everyone <@123> ","allowed_mentions":{"parse":[]},"flags":4})
        );
    }

    #[test]
    fn own_messages_can_be_edited_and_deleted_only_at_the_confirmed_revision() {
        let (mut transport, mut input, first) = posted();
        let mut next = first.clone();
        next["content"] = json!("edited @everyone");
        next["edited_timestamp"] = json!("2026-03-01T10:00:00Z");
        input["path"] = json!("channelEditPost");
        input["text"] = next["content"].clone();
        let (done, requests) = run(
            &mut transport,
            &input,
            review(first.clone(), (200, next.clone())),
        );
        assert_eq!(done.unwrap(), json!({"message":"88","revision":2}));
        assert_eq!(requests.len(), 4);
        assert_eq!(requests[2].method(), reqwest::Method::GET);
        assert_eq!(requests[3].method(), reqwest::Method::PATCH);
        for request in &requests[2..] {
            assert_eq!(
                request.url().as_str(),
                "https://discord.com/api/v10/webhooks/61/synthetic_hook/messages/88"
            );
            assert!(!request.headers().contains_key(header::AUTHORIZATION));
            assert!(!request.headers().contains_key(header::COOKIE));
        }
        let body: Value =
            serde_json::from_slice(requests[3].body().unwrap().as_bytes().unwrap()).unwrap();
        assert_eq!(
            body,
            json!({"content":"edited @everyone","allowed_mentions":{"parse":[]},"flags":4})
        );
        input["path"] = json!("channelDeletePost");
        input.as_object_mut().unwrap().remove("text");
        assert!(run(&mut transport, &input, vec![]).0.is_err());
        input["revision"] = json!(2);
        let (done, requests) = run(&mut transport, &input, review(next, (204, Value::Null)));
        assert_eq!(done.unwrap(), json!({"deleted":"88"}));
        assert_eq!(requests[3].method(), reqwest::Method::DELETE);
        assert_eq!(
            requests[3].url().path(),
            "/api/v10/webhooks/61/synthetic_hook/messages/88"
        );
        assert!(transport.channel.is_some());
        assert!(run(&mut transport, &input, vec![]).0.is_err());
    }

    fn posted() -> (Transport, Value, Value) {
        let (mut transport, input) = connected();
        let message = json!({"id":"88","channel_id":"71","webhook_id":"61",
            "content": input["text"], "edited_timestamp":null, "attachments":[]});
        let (done, _) = run(
            &mut transport,
            &input,
            vec![
                (200, member()),
                (200, issued()["webhook"].take()),
                (200, message.clone()),
            ],
        );
        assert_eq!(done.unwrap(), json!({"message":"88","revision":1}));
        let delete = json!({"path":"channelDeletePost","owner":"42","target":input["target"],
            "message":"88","revision":1});
        (transport, delete, message)
    }

    fn review(message: Value, result: (u16, Value)) -> Vec<(u16, Value)> {
        vec![
            (200, member()),
            (200, issued()["webhook"].take()),
            (200, message),
            result,
        ]
    }

    #[test]
    fn reactions_read_only_an_unchanged_post_and_return_counts_without_identities() {
        let (mut transport, mut input, mut message) = posted();
        input["path"] = json!("channelReactions");
        message["reactions"] = json!([
            {"count":3, "me":true, "emoji":{"id":null,"name":"👍"}},
            {"count":1, "emoji":{"id":"120","name":"wave","user":{"id":"55"}}},
            {"count":2, "emoji":{"id":"121","name":null}}
        ]);
        let check = |post: Value| {
            vec![
                (200, member()),
                (200, issued()["webhook"].take()),
                (200, post),
            ]
        };
        let (done, requests) = run(&mut transport, &input, check(message.clone()));
        assert_eq!(
            done.unwrap(),
            json!({
                "message":"88","revision":1,"reactions":[
                    {"custom":false,"name":"👍","count":3},
                    {"custom":true,"name":"wave","count":1},
                    {"custom":true,"name":null,"count":2}
                ]
            })
        );
        assert!(
            requests
                .iter()
                .all(|r| r.method() == reqwest::Method::GET && r.body().is_none())
        );
        assert_eq!(
            requests[2].url().path(),
            "/api/v10/webhooks/61/synthetic_hook/messages/88"
        );
        assert!(!requests[2].headers().contains_key(header::AUTHORIZATION));
        message.as_object_mut().unwrap().remove("reactions");
        assert_eq!(
            run(&mut transport, &input, check(message.clone()))
                .0
                .unwrap()["reactions"],
            json!([])
        );
        message["content"] = json!("different");
        let (failed, _) = run(&mut transport, &input, check(message));
        assert_eq!(
            failed.unwrap_err(),
            json!({"error":"channel","issue":"postChanged"})
        );
        assert!(run(&mut transport, &input, vec![]).0.is_err());
    }

    #[test]
    fn a_reaction_check_cannot_be_used_to_browse_other_messages() {
        let (mut transport, mut input, _) = posted();
        input["path"] = json!("channelReactions");
        for (key, value) in [
            ("message", json!("89")),
            ("revision", json!(2)),
            ("owner", json!("97")),
            ("extra", json!(true)),
        ] {
            let mut altered = input.clone();
            altered[key] = value;
            assert!(run(&mut transport, &altered, vec![]).0.is_err());
        }
        let (mut other, _) = connected();
        assert!(run(&mut other, &input, vec![]).0.is_err());
        let (failed, requests) = run(&mut transport, &input, vec![(403, json!({}))]);
        assert_eq!(
            failed.unwrap_err(),
            json!({"error":"channel","issue":"member"})
        );
        assert_eq!(requests.len(), 1);
        assert_eq!(requests[0].method(), reqwest::Method::GET);
    }

    #[test]
    fn a_malformed_reaction_snapshot_cannot_be_partially_published() {
        let one = json!({"count":1,"emoji":{"name":"👍"}});
        for invalid in [
            json!(null),
            json!([one,{"emoji":{"name":"bad"},"count":2}]),
            json!([one,{"emoji":{"name":"👍"},"count":0}]),
            json!([{"emoji":{"id":true},"count":1}]),
            json!(vec![one.clone(); 65]),
        ] {
            assert!(reactions("88", 1, &json!({"reactions":invalid})).is_none());
        }
    }

    #[test]
    fn a_foreign_missing_or_modified_webhook_post_is_never_changed() {
        for (field, invalid) in [
            ("id", json!("11")),
            ("channel_id", json!("22")),
            ("webhook_id", json!("33")),
            ("content", json!("changed elsewhere")),
            ("edited_timestamp", json!("newer")),
            ("attachments", json!([{"id":"44"}])),
            ("embeds", json!([{"title":"extra"}])),
            ("components", json!([{"type":1}])),
            ("poll", json!({})),
            ("missing", Value::Null),
        ] {
            let (mut transport, input, mut message) = posted();
            message[field] = invalid;
            let status = if field == "missing" { 404 } else { 200 };
            let (failed, requests) = run(
                &mut transport,
                &input,
                vec![
                    (200, member()),
                    (200, issued()["webhook"].take()),
                    (status, message),
                ],
            );
            assert_eq!(
                failed.unwrap_err(),
                json!({"error":"channel","issue":"postChanged"})
            );
            assert!(
                requests
                    .iter()
                    .all(|request| request.method() == reqwest::Method::GET)
            );
            assert!(run(&mut transport, &input, vec![]).0.is_err());
            assert!(transport.channel.is_some());
        }
    }

    #[test]
    fn post_ids_are_not_a_grant_and_ambiguous_edits_do_not_retry() {
        let (mut transport, input, message) = posted();
        let (mut other, _) = connected();
        assert!(run(&mut other, &input, vec![]).0.is_err());
        for (key, value) in [
            ("message", json!("89")),
            ("message", json!("../88")),
            ("revision", json!(0)),
            ("token", json!("supplied")),
        ] {
            let mut altered = input.clone();
            altered[key] = value;
            assert!(run(&mut transport, &altered, vec![]).0.is_err());
        }
        let mut edit = input;
        edit["path"] = json!("channelEditPost");
        edit["text"] = json!("updated");
        for response in [
            (204, Value::Null),
            (502, json!({"error":"private"})),
            (200, json!({"id":"89","channel_id":"71","webhook_id":"61"})),
        ] {
            let (failed, requests) = run(&mut transport, &edit, review(message.clone(), response));
            assert_eq!(
                failed.unwrap_err(),
                json!({"error":"channel","issue":"unconfirmed"})
            );
            assert_eq!(requests.len(), 4);
        }
    }

    #[test]
    fn wrong_browser_account_or_channel_consent_keeps_the_directory_grant_unchanged() {
        let mut transport = signed_in();
        for (field, invalid) in [
            ("application_id", json!("12")),
            ("type", json!(2)),
            ("id", json!("../")),
            ("guild_id", json!("54")),
            ("channel_id", json!("3/4")),
            ("token", json!("../../x")),
        ] {
            let mut auth = issued();
            auth["webhook"][field] = invalid;
            let (response, _) = run(&mut transport, &consent(), vec![(200, auth)]);
            assert_eq!(
                response.unwrap_err(),
                json!({"error":"channel","issue":"consent"})
            );
            assert!(transport.channel.is_none());
        }
        for person in [json!({"id":"43"}), json!({"id":"42","bot":true})] {
            assert!(
                run(
                    &mut transport,
                    &consent(),
                    vec![(200, issued()), (200, person)]
                )
                .0
                .is_err()
            );
            assert!(transport.channel.is_none());
            assert_eq!(transport.grant.as_ref().unwrap().bearer, "directory-only");
        }
        let mut invalid = consent();
        invalid["form"]["client_id"] = json!("100000000000000002");
        assert!(run(&mut transport, &invalid, vec![]).0.is_err());
        assert!(transport.grant.as_ref().unwrap().route(GUILDS).is_some());
    }

    #[test]
    fn a_past_timeout_on_the_same_member_response_allows_an_explicit_post() {
        let (mut transport, input) = connected();
        let mut current = member();
        current["communication_disabled_until"] = json!("2024-01-02T10:59:59.999999+01:00");
        let (reply, requests) = run(
            &mut transport,
            &input,
            vec![
                (200, current),
                (200, issued()["webhook"].take()),
                (200, json!({"id":"88","channel_id":"71","webhook_id":"61"})),
            ],
        );
        assert_eq!(reply.unwrap()["message"], "88");
        assert_eq!(requests.len(), 3);
        assert_eq!(requests[2].method(), reqwest::Method::POST);
    }

    #[test]
    fn missing_server_time_and_active_or_ambiguous_timeouts_cannot_authorize_writes() {
        assert!(timeout_clear(&Value::Null, None));
        let past = json!("2000-01-01T10:00:00Z");
        assert!(!timeout_clear(&past, None));
        assert!(!timeout_clear(
            &past,
            Some(&header::HeaderValue::from_static("unknown"))
        ));
        let (mut transport, input) = connected();
        for value in [
            json!("2024-01-02T10:00:00Z"),
            json!("2024-01-02T10:00:00.001Z"),
            json!("2024-01-02T10:00:00-03:00"),
            json!("2024-01-02T09:00:00"),
            json!("invalid"),
            json!(false),
        ] {
            let mut current = member();
            current["communication_disabled_until"] = value;
            let (reply, requests) = run(&mut transport, &input, vec![(200, current)]);
            assert_eq!(
                reply.unwrap_err(),
                json!({"error":"channel","issue":"member"})
            );
            assert_eq!(requests.len(), 1);
        }
    }

    #[test]
    fn unreviewed_requests_and_removed_memberships_never_post() {
        let (mut transport, input) = connected();
        assert!(run(&mut transport, &consent(), vec![]).0.is_err());
        for (key, value) in [
            ("owner", json!("43")),
            ("text", json!("   ")),
            ("text", json!("x".repeat(2001))),
            ("token", json!("x")),
            ("url", json!("https://example.invalid")),
        ] {
            let mut altered = input.clone();
            altered[key] = value;
            assert!(run(&mut transport, &altered, vec![]).0.is_err());
        }
        for key in ["name", "guild", "channel", "owner", "hook"] {
            let mut altered = input.clone();
            altered["target"][key] = json!("500");
            assert!(run(&mut transport, &altered, vec![]).0.is_err());
        }
        for response in [
            (404, json!({})),
            (200, json!({"user":{"id":"42"},"pending":true})),
            (
                200,
                json!({"user":{"id":"42"},"communication_disabled_until":"2099-01-01T10:00:00Z"}),
            ),
            (200, json!({"user":{"id":"44"}})),
        ] {
            assert!(run(&mut transport, &input, vec![response]).0.is_err());
        }
        transport.grant.as_mut().unwrap().guilds.clear();
        transport.retire_missing_channel();
        assert!(transport.channel.is_none());
        assert!(run(&mut transport, &input, vec![]).0.is_err());
    }

    #[test]
    fn a_moved_or_renamed_destination_retires_access_before_posting() {
        for key in ["id", "application_id", "channel_id", "guild_id", "name"] {
            let (mut transport, input) = connected();
            let mut moved = issued()["webhook"].take();
            moved[key] = json!("99");
            let (failure, _) = run(&mut transport, &input, vec![(200, member()), (200, moved)]);
            assert_eq!(
                failure.unwrap_err(),
                json!({"error":"channel","issue":"changed"})
            );
            assert!(transport.channel.is_none());
        }
    }

    #[test]
    fn ambiguous_acknowledgements_are_never_retried_and_rate_limits_apply_to_the_login() {
        let (mut transport, input) = connected();
        let hook = issued()["webhook"].take();
        for response in [
            (200, json!({"id":"88","webhook_id":"2","channel_id":"71"})),
            (204, Value::Null),
            (503, json!({"token":"private"})),
        ] {
            let (failed, _) = run(
                &mut transport,
                &input,
                vec![(200, member()), (200, hook.clone()), response],
            );
            assert_eq!(
                failed.unwrap_err(),
                json!({"error":"channel","issue":"unconfirmed"})
            );
        }
        let (limited, _) = run(
            &mut transport,
            &input,
            vec![
                (200, member()),
                (200, hook),
                (429, json!({"retry_after":2.1})),
            ],
        );
        assert_eq!(
            limited.unwrap_err(),
            json!({"error":"rateLimited","seconds":3})
        );
        let failed = RUNTIME
            .as_ref()
            .unwrap()
            .block_on(transport.execute(&input))
            .unwrap_err();
        assert_eq!(failed.reply()["error"], "rateLimited");
    }

    #[test]
    fn local_disconnect_preserves_all_remote_limits_and_needs_no_client() {
        let runtime = RUNTIME.as_ref().unwrap();
        for expired in [true, false] {
            let (mut transport, send) = connected();
            transport.client = None;
            let release = json!({"path":"channelForget","owner":"42","target":send["target"]});
            let mut remove = release.clone();
            remove["path"] = json!("channelRemove");
            let retry = (!expired).then(|| Instant::now() + Duration::from_secs(60));
            transport.retry = retry;
            let expected = if expired {
                transport.grant.as_mut().unwrap().expires = Instant::now();
                "expired"
            } else {
                "rateLimited"
            };
            for command in [&send, &remove] {
                let error = runtime.block_on(transport.execute(command)).unwrap_err();
                assert_eq!(error.reply()["error"], expected);
            }
            for invalid in [
                json!({"path":"channelForget","owner":"43","target":send["target"]}),
                json!({"path":"channelForget","owner":"42","target":send["target"],"text":"no"}),
            ] {
                assert!(runtime.block_on(transport.execute(&invalid)).is_err());
                assert!(transport.channel.is_some());
            }
            let result = runtime
                .block_on(transport.execute(&release))
                .map_err(|error| error.reply());
            assert_eq!(result, Ok(json!({"forgotten":true})));
            assert!(transport.client.is_none());
            assert!(transport.channel.is_none());
            assert!(transport.grant.is_some());
            assert_eq!(transport.retry, retry);
            let error = runtime.block_on(transport.execute(&send)).unwrap_err();
            assert_eq!(error.reply()["error"], expected);
        }
    }

    #[test]
    fn cancelled_channel_consent_drops_only_the_matching_local_credential() {
        let (mut transport, mut input) = connected();
        let runtime = RUNTIME.as_ref().unwrap();
        input["path"] = json!("channelForget");
        input.as_object_mut().unwrap().remove("text");
        input["target"]["channel"] = json!("99");
        assert!(runtime.block_on(transport.execute(&input)).is_err());
        assert!(transport.channel.is_some());
        input["target"]["channel"] = json!("71");
        assert_eq!(
            runtime.block_on(transport.execute(&input)).ok(),
            Some(json!({"forgotten":true}))
        );
        assert!(transport.channel.is_none());
        assert!(transport.grant.is_some());
    }

    #[test]
    fn explicit_removal_only_deletes_this_sessions_matching_webhook() {
        let (mut transport, input) = connected();
        let remove = json!({"path":"channelRemove","owner":"42","target":input["target"]});
        let (reply, requests) = run(
            &mut transport,
            &remove,
            vec![
                (200, member()),
                (200, issued()["webhook"].take()),
                (204, Value::Null),
            ],
        );
        assert_eq!(reply.unwrap(), json!({"removed":true}));
        assert_eq!(requests[2].method(), reqwest::Method::DELETE);
        assert_eq!(
            requests[2].url().as_str(),
            "https://discord.com/api/v10/webhooks/61/synthetic_hook"
        );
        assert!(transport.channel.is_none());
        assert!(transport.grant.is_some());
        assert!(run(&mut transport, &input, vec![]).0.is_err());
    }
}
