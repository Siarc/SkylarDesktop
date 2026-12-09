//! Group chats: multi-user chat rooms (XEP-0045), direct invitations
//! (XEP-0249). Bookmarks (XEP-0402) are in `bookmarks.rs`.
//!
//! The core remembers the rooms we joined in [`MucState`] (shared with the
//! session handle). Joining sends presence to `room/nick` and asks for no
//! history (`maxstanzas=0`: history comes from the room's archive, MAM);
//! our self-presence (status 110) completes the join. After a fresh
//! session (not after XEP-0198 resumption, which keeps the room presence)
//! every remembered room is joined again by [`MucFeature`].
//!
//! Incoming room traffic: presences from `room/nick` update the occupant
//! list (nick, real JID: Skylar rooms are non-anonymous, affiliation,
//! role) and become `Occupant` events; our own self-presence becomes
//! `RoomJoined` or `RoomLeft` (left, kicked, banned, removed, destroyed).
//! Groupchat messages go through the normal message path (`message.rs`)
//! marked `groupchat`, then [`annotate`] fills in the sender's real JID
//! and whether the message is our own reflected copy (by origin id).
//!
//! Sending: any message the session sends to the bare JID of a room we
//! know (joined or joining) becomes a `groupchat` message without receipt
//! requests or markers ([`to_groupchat`]), so `send_message`,
//! `send_payload`, corrections, retractions, replies, reactions and chat
//! states all work for rooms unchanged.
//!
//! The parser types for `muc#admin` and `muc#owner` are here (xmpp-parsers
//! has none), built and read as plain elements.

use std::collections::{BTreeMap, HashMap, VecDeque};
use std::sync::Arc;

use tokio_xmpp::jid::{BareJid, Jid};
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::message::{Id, Lang, Message, MessageType};
use tokio_xmpp::parsers::ns;
use tokio_xmpp::parsers::presence::{Presence, Type as PresenceType};
use tokio_xmpp::Stanza;

use crate::iq::IqError;
use crate::router::{Effects, Feature, OnlineInfo};
use crate::worker::Shared;
use crate::{XmppEvent, XmppEventKind};

pub(crate) const MUC: &str = "http://jabber.org/protocol/muc";
pub(crate) const MUC_USER: &str = "http://jabber.org/protocol/muc#user";
pub(crate) const MUC_ADMIN: &str = "http://jabber.org/protocol/muc#admin";
pub(crate) const MUC_OWNER: &str = "http://jabber.org/protocol/muc#owner";
pub(crate) const MUC_ROOMCONFIG: &str = "http://jabber.org/protocol/muc#roomconfig";
/// XEP-0249 direct invitations.
pub(crate) const CONFERENCE: &str = "jabber:x:conference";
const STANZAS: &str = "urn:ietf:params:xml:ns:xmpp-stanzas";

/// How many of our own sent ids per room are remembered to recognise their
/// reflection.
const SENT_MEMORY: usize = 512;

fn attr(name: &str) -> tokio_xmpp::minidom::rxml::NcName {
    name.try_into().expect("valid XML name")
}

/// A room we are in (or joining), as the app sees it.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct JoinedRoom {
    /// The room's bare JID.
    pub room: String,
    /// Our nick in the room.
    pub nick: String,
    /// Our affiliation: `owner`, `admin`, `member`, `none`.
    pub affiliation: String,
    /// Our role: `moderator`, `participant`, `visitor`.
    pub role: String,
    /// The join created the room (status 201).
    pub created: bool,
    /// The room's subject, once known.
    pub subject: Option<String>,
    /// The join completed (false while joining or rejoining).
    pub joined: bool,
}

/// Someone in a room.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Occupant {
    pub nick: String,
    /// The occupant JID, `room/nick`.
    pub jid: String,
    /// Their real bare JID (rooms are non-anonymous on our server).
    pub real_jid: Option<String>,
    pub affiliation: String,
    pub role: String,
    /// Presence `show`: `chat`, `away`, `dnd`, `xa`, or `None`.
    pub show: Option<String>,
}

/// An entry of a room's affiliation list (`muc#admin`).
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct RoomMember {
    /// Bare JID.
    pub jid: String,
    /// `owner`, `admin`, `member` or `outcast`.
    pub affiliation: String,
    /// Their reserved nick, if the room says.
    pub nick: Option<String>,
}

/// Room settings (`muc#roomconfig`). `None` leaves a setting as it is when
/// writing, and means "not offered by the room" when reading.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct RoomConfig {
    pub name: Option<String>,
    pub description: Option<String>,
    /// The room survives its last occupant leaving.
    pub persistent: Option<bool>,
    /// Only members may join.
    pub members_only: Option<bool>,
    /// Every occupant sees real JIDs (`whois` anyone).
    pub non_anonymous: Option<bool>,
    /// The room keeps an archive (MAM).
    pub archiving: Option<bool>,
    /// Occupants may invite others.
    pub allow_invites: Option<bool>,
    /// Listed in the service's room directory.
    pub public: Option<bool>,
    /// Occupants may change the subject.
    pub change_subject: Option<bool>,
    /// A password to join; `Some("")` removes it.
    pub password: Option<String>,
}

impl RoomConfig {
    /// The settings Skylar groups use: persistent, members-only,
    /// non-anonymous, archived, not listed.
    pub fn skylar_group(name: Option<String>) -> Self {
        RoomConfig {
            name,
            persistent: Some(true),
            members_only: Some(true),
            non_anonymous: Some(true),
            archiving: Some(true),
            allow_invites: Some(false),
            public: Some(false),
            change_subject: Some(false),
            ..RoomConfig::default()
        }
    }

    fn is_empty(&self) -> bool {
        *self == RoomConfig::default()
    }
}

// --- State -----------------------------------------------------------------

#[derive(Debug, Clone, Default)]
pub(crate) struct RoomState {
    pub nick: String,
    pub password: Option<String>,
    pub joined: bool,
    /// We sent unavailable presence; forget the room when it is confirmed.
    pub leaving: bool,
    pub affiliation: String,
    pub role: String,
    pub created: bool,
    pub subject: Option<String>,
    pub occupants: BTreeMap<String, Occupant>,
    /// Origin ids of our own recent messages to this room.
    sent: VecDeque<String>,
}

impl RoomState {
    pub(crate) fn info(&self, room: &BareJid) -> JoinedRoom {
        JoinedRoom {
            room: room.to_string(),
            nick: self.nick.clone(),
            affiliation: self.affiliation.clone(),
            role: self.role.clone(),
            created: self.created,
            subject: self.subject.clone(),
            joined: self.joined,
        }
    }

    pub(crate) fn remember_sent(&mut self, id: &str) {
        if self.sent.len() >= SENT_MEMORY {
            self.sent.pop_front();
        }
        self.sent.push_back(id.to_owned());
    }

    fn sent_by_us(&self, id: &str) -> bool {
        self.sent.iter().any(|s| s == id)
    }
}

/// The rooms we are in, joining or rejoining.
#[derive(Debug, Default)]
pub(crate) struct MucState {
    pub rooms: HashMap<BareJid, RoomState>,
}

impl MucState {
    pub(crate) fn rooms(&self) -> Vec<JoinedRoom> {
        let mut out: Vec<_> = self.rooms.iter().map(|(jid, r)| r.info(jid)).collect();
        out.sort_by(|a, b| a.room.cmp(&b.room));
        out
    }

    pub(crate) fn occupants(&self, room: &BareJid) -> Vec<Occupant> {
        self.rooms
            .get(room)
            .map(|r| r.occupants.values().cloned().collect())
            .unwrap_or_default()
    }

    /// True for the bare JID of a room we know (and are not leaving).
    pub(crate) fn is_room(&self, jid: &Jid) -> bool {
        jid.resource().is_none() && self.rooms.get(&jid.to_bare()).is_some_and(|r| !r.leaving)
    }
}

/// Locks the shared room state.
pub(crate) fn lock(shared: &Shared) -> std::sync::MutexGuard<'_, MucState> {
    shared.rooms.lock().unwrap_or_else(|p| p.into_inner())
}

// --- Stanzas we send ---------------------------------------------------------

/// Join presence for `room/nick`, asking for no history (MAM has it).
pub(crate) fn join_presence(room: &BareJid, nick: &str, password: Option<&str>) -> Result<Presence, String> {
    let to = room
        .with_resource_str(nick)
        .map_err(|e| format!("invalid nick {nick:?}: {e}"))?;
    let mut x = Element::builder("x", MUC).append(
        Element::builder("history", MUC)
            .attr(attr("maxstanzas"), "0")
            .build(),
    );
    if let Some(p) = password.filter(|p| !p.is_empty()) {
        x = x.append(Element::builder("password", MUC).append(p).build());
    }
    let mut p = Presence::available().with_to(Jid::from(to));
    p.payloads.push(x.build());
    Ok(p)
}

/// Presence to `room/nick` without the join element: a nick change.
pub(crate) fn nick_presence(room: &BareJid, nick: &str) -> Result<Presence, String> {
    let to = room
        .with_resource_str(nick)
        .map_err(|e| format!("invalid nick {nick:?}: {e}"))?;
    Ok(Presence::available().with_to(Jid::from(to)))
}

pub(crate) fn leave_presence(room: &BareJid, nick: &str) -> Presence {
    let to = room
        .with_resource_str(nick)
        .map(Jid::from)
        .unwrap_or_else(|_| Jid::from(room.clone()));
    Presence::new(PresenceType::Unavailable).with_to(to)
}

/// Makes `m` (addressed to a room's bare JID) a groupchat message: no
/// receipt request or markable (no per-member receipts in groups).
pub(crate) fn to_groupchat(m: &mut Message) {
    m.type_ = MessageType::Groupchat;
    m.payloads
        .retain(|p| !p.is("request", ns::RECEIPTS) && !p.is("markable", crate::message::CHAT_MARKERS));
}

/// The origin id of an outgoing message (equal to its id for ours).
pub(crate) fn outgoing_origin_id(m: &Message) -> Option<String> {
    m.payloads
        .iter()
        .find(|p| p.is("origin-id", ns::SID))
        .and_then(|p| p.attr("id"))
        .map(str::to_owned)
        .or_else(|| m.id.as_ref().map(|i| i.0.clone()))
}

/// A subject change.
pub(crate) fn subject_message(id: String, room: &BareJid, subject: &str) -> Message {
    let mut m = Message::new_with_type(MessageType::Groupchat, Some(Jid::from(room.clone())));
    m.id = Some(Id(id));
    m.subjects.insert(Lang(String::new()), subject.to_owned());
    m
}

/// A mediated invitation (XEP-0045 §7.8.2), sent through the room.
pub(crate) fn mediated_invite(id: String, room: &BareJid, invitee: &BareJid, reason: Option<&str>) -> Message {
    let mut invite = Element::builder("invite", MUC_USER).attr(attr("to"), invitee.to_string());
    if let Some(r) = reason.filter(|r| !r.is_empty()) {
        invite = invite.append(Element::builder("reason", MUC_USER).append(r).build());
    }
    let mut m = Message::new_with_type(MessageType::Normal, Some(Jid::from(room.clone())));
    m.id = Some(Id(id));
    m.payloads
        .push(Element::builder("x", MUC_USER).append(invite.build()).build());
    m
}

/// Declines a mediated invitation from `inviter`.
pub(crate) fn decline(id: String, room: &BareJid, inviter: &BareJid, reason: Option<&str>) -> Message {
    let mut d = Element::builder("decline", MUC_USER).attr(attr("to"), inviter.to_string());
    if let Some(r) = reason.filter(|r| !r.is_empty()) {
        d = d.append(Element::builder("reason", MUC_USER).append(r).build());
    }
    let mut m = Message::new_with_type(MessageType::Normal, Some(Jid::from(room.clone())));
    m.id = Some(Id(id));
    m.payloads.push(Element::builder("x", MUC_USER).append(d.build()).build());
    m
}

/// A direct invitation (XEP-0249) to `to`, stored offline.
pub(crate) fn direct_invite(id: String, to: &BareJid, room: &BareJid, reason: Option<&str>) -> Message {
    let mut x = Element::builder("x", CONFERENCE).attr(attr("jid"), room.to_string());
    if let Some(r) = reason.filter(|r| !r.is_empty()) {
        x = x.attr(attr("reason"), r);
    }
    let mut m = Message::new_with_type(MessageType::Normal, Some(Jid::from(to.clone())));
    m.id = Some(Id(id.clone()));
    m.payloads.push(x.build());
    m.payloads.push(crate::message::origin_id(&id));
    m.payloads
        .push(Element::builder("store", crate::payload::HINTS).build());
    m
}

// --- muc#admin and muc#owner -------------------------------------------------

/// Checks an affiliation name.
pub(crate) fn check_affiliation(a: &str) -> Result<(), String> {
    match a {
        "owner" | "admin" | "member" | "outcast" | "none" => Ok(()),
        other => Err(format!("unknown affiliation: {other}")),
    }
}

/// Checks a role name.
pub(crate) fn check_role(r: &str) -> Result<(), String> {
    match r {
        "moderator" | "participant" | "visitor" | "none" => Ok(()),
        other => Err(format!("unknown role: {other}")),
    }
}

/// Asks for everyone with `affiliation`.
pub(crate) fn affiliation_list_request(affiliation: &str) -> Element {
    Element::builder("query", MUC_ADMIN)
        .append(Element::builder("item", MUC_ADMIN).attr(attr("affiliation"), affiliation).build())
        .build()
}

/// Changes the affiliation of `jid`.
pub(crate) fn set_affiliation_request(jid: &BareJid, affiliation: &str, reason: Option<&str>) -> Element {
    let mut item = Element::builder("item", MUC_ADMIN)
        .attr(attr("affiliation"), affiliation)
        .attr(attr("jid"), jid.to_string());
    if let Some(r) = reason.filter(|r| !r.is_empty()) {
        item = item.append(Element::builder("reason", MUC_ADMIN).append(r).build());
    }
    Element::builder("query", MUC_ADMIN).append(item.build()).build()
}

/// Changes the role of the occupant `nick` (`none` kicks).
pub(crate) fn set_role_request(nick: &str, role: &str, reason: Option<&str>) -> Element {
    let mut item = Element::builder("item", MUC_ADMIN)
        .attr(attr("nick"), nick)
        .attr(attr("role"), role);
    if let Some(r) = reason.filter(|r| !r.is_empty()) {
        item = item.append(Element::builder("reason", MUC_ADMIN).append(r).build());
    }
    Element::builder("query", MUC_ADMIN).append(item.build()).build()
}

/// The affiliation list in a `muc#admin` reply.
pub(crate) fn parse_affiliation_list(el: Option<Element>) -> Result<Vec<RoomMember>, String> {
    let Some(el) = el else { return Ok(Vec::new()) };
    if !el.is("query", MUC_ADMIN) {
        return Err("not a muc#admin reply".into());
    }
    let mut out = Vec::new();
    for item in el.children().filter(|c| c.is("item", MUC_ADMIN)) {
        let Some(jid) = item.attr("jid").and_then(|j| Jid::new(j).ok()) else {
            continue;
        };
        out.push(RoomMember {
            jid: jid.to_bare().to_string(),
            affiliation: item.attr("affiliation").unwrap_or("none").to_owned(),
            nick: item.attr("nick").map(str::to_owned),
        });
    }
    Ok(out)
}

pub(crate) fn owner_query() -> Element {
    Element::builder("query", MUC_OWNER).build()
}

/// Accepts the default configuration of a new room (an instant room).
pub(crate) fn instant_room_request() -> Element {
    Element::builder("query", MUC_OWNER)
        .append(
            Element::builder("x", ns::DATA_FORMS)
                .attr(attr("type"), "submit")
                .build(),
        )
        .build()
}

pub(crate) fn destroy_request(reason: Option<&str>) -> Element {
    let mut d = Element::builder("destroy", MUC_OWNER);
    if let Some(r) = reason.filter(|r| !r.is_empty()) {
        d = d.append(Element::builder("reason", MUC_OWNER).append(r).build());
    }
    Element::builder("query", MUC_OWNER).append(d.build()).build()
}

/// Field vars for each setting, in order of preference (the standard
/// `muc#roomconfig` names, then ejabberd's own).
const NAME: &[&str] = &["muc#roomconfig_roomname"];
const DESCRIPTION: &[&str] = &["muc#roomconfig_roomdesc"];
const PERSISTENT: &[&str] = &["muc#roomconfig_persistentroom"];
const MEMBERS_ONLY: &[&str] = &["muc#roomconfig_membersonly"];
const WHOIS: &[&str] = &["muc#roomconfig_whois"];
const ARCHIVING: &[&str] = &["mam", "muc#roomconfig_enablearchiving", "muc#roomconfig_enablelogging"];
const ALLOW_INVITES: &[&str] = &["muc#roomconfig_allowinvites"];
const PUBLIC: &[&str] = &["muc#roomconfig_publicroom"];
const CHANGE_SUBJECT: &[&str] = &["muc#roomconfig_changesubject"];
const PASSWORD_PROTECTED: &[&str] = &["muc#roomconfig_passwordprotectedroom"];
const PASSWORD: &[&str] = &["muc#roomconfig_roomsecret"];

/// The fields of a data form: var → values.
fn form_fields(form: &Element) -> BTreeMap<String, Vec<String>> {
    form.children()
        .filter(|f| f.is("field", ns::DATA_FORMS))
        .filter_map(|f| {
            let var = f.attr("var")?.to_owned();
            let values = f
                .children()
                .filter(|v| v.is("value", ns::DATA_FORMS))
                .map(|v| v.text())
                .collect();
            Some((var, values))
        })
        .collect()
}

fn find_form(el: &Element) -> Option<&Element> {
    el.get_child("x", ns::DATA_FORMS)
}

fn parse_bool(v: &str) -> bool {
    matches!(v.trim(), "1" | "true")
}

/// The settings in a `muc#owner` configuration form.
pub(crate) fn parse_config(el: Option<Element>) -> Result<RoomConfig, String> {
    let el = el.ok_or("empty room configuration reply")?;
    if !el.is("query", MUC_OWNER) {
        return Err("not a muc#owner reply".into());
    }
    let form = find_form(&el).ok_or("no configuration form")?;
    let fields = form_fields(form);
    let get = |vars: &[&str]| vars.iter().find_map(|v| fields.get(*v)).map(|vals| vals.join("\n"));
    let flag = |vars: &[&str]| get(vars).map(|v| parse_bool(&v));
    Ok(RoomConfig {
        name: get(NAME),
        description: get(DESCRIPTION),
        persistent: flag(PERSISTENT),
        members_only: flag(MEMBERS_ONLY),
        non_anonymous: get(WHOIS).map(|v| v.trim() == "anyone"),
        archiving: flag(ARCHIVING),
        allow_invites: flag(ALLOW_INVITES),
        public: flag(PUBLIC),
        change_subject: flag(CHANGE_SUBJECT),
        password: get(PASSWORD),
    })
}

fn submit_field(var: &str, values: &[String]) -> Element {
    let mut f = Element::builder("field", ns::DATA_FORMS).attr(attr("var"), var);
    for v in values {
        f = f.append(Element::builder("value", ns::DATA_FORMS).append(v.as_str()).build());
    }
    f.build()
}

/// The submitted form for `wanted`, given the room's current form: only
/// the settings that are set, under the field names the room uses.
/// Settings the room does not offer are skipped.
pub(crate) fn config_submit(current: Option<&Element>, wanted: &RoomConfig) -> Element {
    let fields = current
        .and_then(find_form)
        .map(form_fields)
        .unwrap_or_default();
    let offered = |vars: &[&'static str]| -> Option<&'static str> {
        if fields.is_empty() {
            // No form to look at: use the standard name.
            return vars.first().copied();
        }
        vars.iter().copied().find(|v| fields.contains_key(*v))
    };
    let mut x = Element::builder("x", ns::DATA_FORMS)
        .attr(attr("type"), "submit")
        .build();
    x.append_child(
        Element::builder("field", ns::DATA_FORMS)
            .attr(attr("var"), "FORM_TYPE")
            .attr(attr("type"), "hidden")
            .append(Element::builder("value", ns::DATA_FORMS).append(MUC_ROOMCONFIG).build())
            .build(),
    );
    let mut add = |vars: &[&'static str], value: Option<String>| {
        if let (Some(var), Some(value)) = (offered(vars), value) {
            x.append_child(submit_field(var, &[value]));
        }
    };
    let b = |v: Option<bool>| v.map(|v| if v { "1".to_owned() } else { "0".to_owned() });
    add(NAME, wanted.name.clone());
    add(DESCRIPTION, wanted.description.clone());
    add(PERSISTENT, b(wanted.persistent));
    add(MEMBERS_ONLY, b(wanted.members_only));
    add(
        WHOIS,
        wanted
            .non_anonymous
            .map(|v| if v { "anyone".to_owned() } else { "moderators".to_owned() }),
    );
    add(ARCHIVING, b(wanted.archiving));
    add(ALLOW_INVITES, b(wanted.allow_invites));
    add(PUBLIC, b(wanted.public));
    add(CHANGE_SUBJECT, b(wanted.change_subject));
    if let Some(p) = &wanted.password {
        add(PASSWORD_PROTECTED, b(Some(!p.is_empty())));
        add(PASSWORD, Some(p.clone()));
    }
    Element::builder("query", MUC_OWNER).append(x).build()
}

pub(crate) fn config_is_empty(c: &RoomConfig) -> bool {
    c.is_empty()
}

// --- Incoming ------------------------------------------------------------------

/// What a `muc#user` element says.
#[derive(Debug, Default, Clone)]
struct UserX {
    codes: Vec<u32>,
    affiliation: Option<String>,
    role: Option<String>,
    real_jid: Option<BareJid>,
    /// New nick (303) or the item's nick.
    nick: Option<String>,
    actor: Option<String>,
    reason: Option<String>,
    destroyed: bool,
    destroy_reason: Option<String>,
    /// Alternative venue of a destroyed room.
    destroy_venue: Option<String>,
}

fn user_x(payloads: &[Element]) -> Option<UserX> {
    let x = payloads.iter().find(|p| p.is("x", MUC_USER))?;
    let mut out = UserX::default();
    for c in x.children() {
        if c.is("status", MUC_USER) {
            if let Some(code) = c.attr("code").and_then(|c| c.parse().ok()) {
                out.codes.push(code);
            }
        } else if c.is("item", MUC_USER) && out.affiliation.is_none() {
            out.affiliation = c.attr("affiliation").map(str::to_owned);
            out.role = c.attr("role").map(str::to_owned);
            out.real_jid = c.attr("jid").and_then(|j| Jid::new(j).ok()).map(|j| j.to_bare());
            out.nick = c.attr("nick").map(str::to_owned);
            if let Some(a) = c.get_child("actor", MUC_USER) {
                out.actor = a.attr("nick").or(a.attr("jid")).map(str::to_owned);
            }
            out.reason = c
                .get_child("reason", MUC_USER)
                .map(|r| r.text())
                .filter(|r| !r.trim().is_empty());
        } else if c.is("destroy", MUC_USER) {
            out.destroyed = true;
            out.destroy_venue = c.attr("jid").map(str::to_owned);
            out.destroy_reason = c
                .get_child("reason", MUC_USER)
                .map(|r| r.text())
                .filter(|r| !r.trim().is_empty());
        }
    }
    Some(out)
}

/// The condition of an error stanza's `<error/>` (e.g. `conflict`).
fn error_condition(payloads: &[Element]) -> (String, String, Option<String>) {
    let Some(err) = payloads.iter().find(|p| p.name() == "error") else {
        return ("cancel".into(), "undefined-condition".into(), None);
    };
    let kind = err.attr("type").unwrap_or("cancel").to_owned();
    let condition = err
        .children()
        .find(|c| c.ns() == STANZAS && c.name() != "text")
        .map(|c| c.name().to_owned())
        .unwrap_or_else(|| "undefined-condition".into());
    let text = err
        .children()
        .find(|c| c.ns() == STANZAS && c.name() == "text")
        .map(|t| t.text())
        .filter(|t| !t.is_empty());
    (kind, condition, text)
}

fn show_name(p: &Presence) -> Option<String> {
    use tokio_xmpp::parsers::presence::Show;
    p.show.as_ref().map(|s| {
        match s {
            Show::Away => "away",
            Show::Chat => "chat",
            Show::Dnd => "dnd",
            Show::Xa => "xa",
        }
        .to_owned()
    })
}

/// The result of a join attempt, for whoever waits on it.
pub(crate) type JoinResult = Result<JoinedRoom, IqError>;

/// What a room presence produced.
#[derive(Default)]
pub(crate) struct PresenceOutcome {
    pub events: Vec<XmppEvent>,
    /// A join completed or failed.
    pub join: Option<(BareJid, JoinResult)>,
}

fn room_event(kind: XmppEventKind, room: &BareJid) -> XmppEvent {
    let mut e = XmppEvent::new(kind);
    e.room = Some(room.to_string());
    e
}

/// Why we are no longer in a room, from our unavailable self-presence.
fn leave_reason(x: &UserX) -> &'static str {
    if x.destroyed {
        "destroyed"
    } else if x.codes.contains(&301) {
        "banned"
    } else if x.codes.contains(&307) {
        "kicked"
    } else if x.codes.contains(&321) {
        "affiliation"
    } else if x.codes.contains(&322) {
        "members-only"
    } else if x.codes.contains(&332) {
        "shutdown"
    } else if x.codes.contains(&333) {
        "error"
    } else {
        "left"
    }
}

/// Handles a presence from a room. `None`: not room traffic (handle it as
/// a contact's presence).
pub(crate) fn handle_presence(state: &mut MucState, p: &Presence) -> Option<PresenceOutcome> {
    let from = p.from.as_ref()?;
    let room = from.to_bare();
    let x = user_x(&p.payloads);
    let Some(rs) = state.rooms.get_mut(&room) else {
        // Room traffic for a room we are not in (e.g. after leaving): drop.
        return x.is_some().then(PresenceOutcome::default);
    };
    let mut out = PresenceOutcome::default();
    let Some(nick) = from.resource().map(|r| r.as_str().to_owned()) else {
        // From the room itself (an error to a join, usually).
        if p.type_ == PresenceType::Error && !rs.joined {
            let (kind, condition, text) = error_condition(&p.payloads);
            state.rooms.remove(&room);
            let mut e = room_event(XmppEventKind::RoomJoinFailed, &room);
            e.text = Some(condition.clone());
            e.reason = text.clone();
            out.events.push(e);
            out.join = Some((room, Err(IqError::Stanza { error_type: kind, condition, text })));
        }
        return Some(out);
    };

    if p.type_ == PresenceType::Error {
        let (kind, condition, text) = error_condition(&p.payloads);
        if !rs.joined || nick == rs.nick {
            // Our join (or rejoin, or nick change) failed.
            if rs.joined {
                // A nick change was refused: we stay in under the old nick.
                let mut e = room_event(XmppEventKind::RoomJoinFailed, &room);
                e.nick = Some(nick);
                e.text = Some(condition);
                e.reason = text;
                out.events.push(e);
                return Some(out);
            }
            state.rooms.remove(&room);
            let mut e = room_event(XmppEventKind::RoomJoinFailed, &room);
            e.nick = Some(nick);
            e.text = Some(condition.clone());
            e.reason = text.clone();
            out.events.push(e);
            out.join = Some((room, Err(IqError::Stanza { error_type: kind, condition, text })));
        } else {
            let mut e = room_event(XmppEventKind::RoomJoinFailed, &room);
            e.nick = Some(nick);
            e.text = Some(condition);
            e.reason = text;
            out.events.push(e);
        }
        return Some(out);
    }

    let x = x.unwrap_or_default();
    // Status 110 marks presence about ourselves (XEP-0045 §7.2.3).
    // ejabberd leaves it out of the destroy notice, which every occupant
    // gets, so our own nick there is ourselves too.
    let self_presence = x.codes.contains(&110)
        || (x.destroyed && rs.nick == nick);
    let items: Vec<String> = x.codes.iter().map(u32::to_string).collect();
    let occupant = Occupant {
        nick: nick.clone(),
        jid: from.to_string(),
        real_jid: x.real_jid.as_ref().map(ToString::to_string),
        affiliation: x.affiliation.clone().unwrap_or_else(|| "none".into()),
        role: x.role.clone().unwrap_or_else(|| "none".into()),
        show: show_name(p),
    };
    let occupant_event = |available: bool| {
        let mut e = room_event(XmppEventKind::Occupant, &room);
        e.jid = Some(occupant.jid.clone());
        e.nick = Some(occupant.nick.clone());
        e.real_jid = occupant.real_jid.clone();
        e.affiliation = Some(occupant.affiliation.clone());
        e.role = Some(occupant.role.clone());
        e.show = occupant.show.clone();
        e.available = available;
        e.items = items.clone();
        e
    };

    match p.type_ {
        PresenceType::None => {
            rs.occupants.insert(nick.clone(), occupant.clone());
            if self_presence {
                rs.nick = nick.clone();
                rs.affiliation = occupant.affiliation.clone();
                rs.role = occupant.role.clone();
                let newly = !rs.joined;
                if newly {
                    rs.joined = true;
                    rs.created = x.codes.contains(&201);
                }
                let info = rs.info(&room);
                if newly {
                    let mut e = room_event(XmppEventKind::RoomJoined, &room);
                    e.nick = Some(nick.clone());
                    e.real_jid = occupant.real_jid.clone();
                    e.affiliation = Some(info.affiliation.clone());
                    e.role = Some(info.role.clone());
                    e.items = items.clone();
                    e.text = info.subject.clone();
                    out.events.push(e);
                    out.join = Some((room.clone(), Ok(info)));
                }
            }
            out.events.push(occupant_event(true));
        }
        PresenceType::Unavailable => {
            rs.occupants.remove(&nick);
            let mut e = occupant_event(false);
            e.reason = x.reason.clone();
            if x.codes.contains(&303) {
                // A nick change: the new nick follows in a new presence.
                e.text = x.nick.clone();
                if self_presence {
                    if let Some(new) = &x.nick {
                        rs.nick = new.clone();
                    }
                }
                out.events.push(e);
                return Some(out);
            }
            out.events.push(e);
            if self_presence {
                let was_joined = rs.joined;
                state.rooms.remove(&room);
                let mut left = room_event(XmppEventKind::RoomLeft, &room);
                left.nick = Some(nick);
                left.text = Some(leave_reason(&x).to_owned());
                left.reason = if x.destroyed { x.destroy_reason.clone() } else { x.reason.clone() };
                left.ref_jid = x.destroy_venue.clone();
                left.to = x.actor.clone();
                out.events.push(left);
                if !was_joined {
                    out.join = Some((
                        room,
                        Err(IqError::Stanza {
                            error_type: "cancel".into(),
                            condition: "gone".into(),
                            text: Some(leave_reason(&x).into()),
                        }),
                    ));
                }
            }
        }
        _ => {}
    }
    Some(out)
}

/// Room messages that are not chat messages: invitations, declines,
/// subject changes, configuration notices and affiliation changes. `None`
/// when `m` is none of these (handle it as a message).
pub(crate) fn handle_room_notice(state: &mut MucState, m: &Message) -> Option<Vec<XmppEvent>> {
    // An error bounce carries our own stanza back (e.g. a refused
    // invitation); it is a failure, not a notice.
    if m.type_ == MessageType::Error {
        return None;
    }
    let from = m.from.as_ref()?;
    // XEP-0249 direct invitation, from a person. ejabberd also adds this
    // element to the mediated invitations it forwards, so a muc#user
    // invitation wins (handled below, with the real inviter).
    let mediated = m
        .payloads
        .iter()
        .any(|p| p.is("x", MUC_USER) && p.get_child("invite", MUC_USER).is_some());
    if m.type_ != MessageType::Groupchat && !mediated {
        if let Some(x) = m.payloads.iter().find(|p| p.is("x", CONFERENCE)) {
            let room = x.attr("jid").and_then(|j| BareJid::new(j).ok())?;
            let mut e = room_event(XmppEventKind::RoomInvite, &room);
            e.jid = Some(from.to_bare().to_string());
            e.reason = x.attr("reason").map(str::to_owned).filter(|r| !r.is_empty());
            e.namespace = Some(CONFERENCE.to_owned());
            e.id = m.id.as_ref().map(|i| i.0.clone());
            return Some(vec![e]);
        }
    }
    let x_el = m.payloads.iter().find(|p| p.is("x", MUC_USER));
    let room = from.to_bare();
    // XEP-0045 mediated invitation or decline, from the room.
    if let Some(x_el) = x_el {
        if let Some(inv) = x_el.get_child("invite", MUC_USER) {
            let mut e = room_event(XmppEventKind::RoomInvite, &room);
            e.jid = inv
                .attr("from")
                .and_then(|j| Jid::new(j).ok())
                .map(|j| j.to_bare().to_string());
            e.reason = inv.get_child("reason", MUC_USER).map(|r| r.text()).filter(|r| !r.is_empty());
            e.namespace = Some(MUC_USER.to_owned());
            e.id = m.id.as_ref().map(|i| i.0.clone());
            return Some(vec![e]);
        }
        if let Some(d) = x_el.get_child("decline", MUC_USER) {
            let mut e = room_event(XmppEventKind::RoomInviteDeclined, &room);
            e.jid = d
                .attr("from")
                .and_then(|j| Jid::new(j).ok())
                .map(|j| j.to_bare().to_string());
            e.reason = d.get_child("reason", MUC_USER).map(|r| r.text()).filter(|r| !r.is_empty());
            return Some(vec![e]);
        }
    }
    let rs = state.rooms.get_mut(&room)?;
    if m.type_ == MessageType::Error {
        return None;
    }
    // Subject: a groupchat message with a subject and no body.
    if m.type_ == MessageType::Groupchat && m.bodies.is_empty() {
        if let Some((_, subject)) = m.get_best_subject(vec![]) {
            rs.subject = Some(subject.clone()).filter(|s| !s.is_empty());
            let mut e = room_event(XmppEventKind::RoomSubject, &room);
            e.text = Some(subject.clone());
            e.nick = from.resource().map(|r| r.as_str().to_owned());
            e.id = m.id.as_ref().map(|i| i.0.clone());
            return Some(vec![e]);
        }
    }
    // Status codes or affiliation changes from the room itself.
    if from.resource().is_none() {
        if let Some(x) = user_x(&m.payloads) {
            let mut out = Vec::new();
            for item in x_el
                .into_iter()
                .flat_map(|x| x.children())
                .filter(|c| c.is("item", MUC_USER))
            {
                let mut e = room_event(XmppEventKind::RoomAffiliation, &room);
                e.real_jid = item.attr("jid").and_then(|j| Jid::new(j).ok()).map(|j| j.to_bare().to_string());
                e.affiliation = item.attr("affiliation").map(str::to_owned);
                e.role = item.attr("role").map(str::to_owned);
                e.nick = item.attr("nick").map(str::to_owned);
                if e.real_jid.is_some() {
                    out.push(e);
                }
            }
            if !x.codes.is_empty() {
                let mut e = room_event(XmppEventKind::RoomConfigChanged, &room);
                e.items = x.codes.iter().map(u32::to_string).collect();
                out.push(e);
            }
            if !out.is_empty() || m.bodies.is_empty() {
                return Some(out);
            }
        }
    }
    None
}

/// The real JID an archived or live groupchat message gives for its sender
/// (`<x muc#user><item jid=…/>`), if any.
pub(crate) fn message_real_jid(m: &Message) -> Option<String> {
    user_x(&m.payloads)?.real_jid.map(|j| j.to_string())
}

/// Completes a groupchat event: the sender's real JID (from the occupant
/// list when the message does not carry it) and whether it is our own
/// (reflected, or ours in the archive).
pub(crate) fn annotate(state: &MucState, own: &BareJid, e: &mut XmppEvent, live: bool) {
    if !e.groupchat {
        return;
    }
    let Some(room) = e.room.as_deref().and_then(|r| BareJid::new(r).ok()) else {
        return;
    };
    let rs = state.rooms.get(&room);
    if live {
        // Live, the sender's real JID is what the room told us in their
        // presence. ejabberd passes a sender's own `<x muc#user><item
        // jid=…/>` through unchanged, so a claim in the message itself is
        // never trusted here (a member could pose as another).
        e.real_jid = match (rs, e.nick.as_deref()) {
            (Some(rs), Some(nick)) => rs.occupants.get(nick).and_then(|o| o.real_jid.clone()),
            _ => None,
        };
    }
    let ours_by_id = rs.is_some_and(|rs| e.origin_id.as_deref().is_some_and(|id| rs.sent_by_us(id)));
    let ours_by_jid = e.real_jid.as_deref() == Some(own.to_string().as_str());
    let ours_by_nick = e.real_jid.is_none()
        && live
        && rs.is_some_and(|rs| e.nick.as_deref() == Some(rs.nick.as_str()));
    e.outgoing = ours_by_id || ours_by_jid || ours_by_nick;
    if e.outgoing && e.real_jid.is_none() {
        e.real_jid = Some(own.to_string());
    }
}

// --- Rejoin after a fresh session ----------------------------------------------

/// Joins the rooms we were in again after a fresh session (a resumed stream
/// keeps the room presence). Also lists the MUC features for disco.
pub(crate) struct MucFeature {
    shared: Arc<Shared>,
}

impl MucFeature {
    pub(crate) fn new(shared: Arc<Shared>) -> Self {
        Self { shared }
    }
}

impl Feature for MucFeature {
    fn disco_features(&self) -> &[&'static str] {
        &[MUC, CONFERENCE]
    }

    fn on_online(&mut self, info: OnlineInfo, fx: &mut Effects) {
        if info.resumed {
            return;
        }
        let mut state = lock(&self.shared);
        state.rooms.retain(|_, r| !r.leaving);
        for (room, rs) in state.rooms.iter_mut() {
            rs.joined = false;
            rs.occupants.clear();
            match join_presence(room, &rs.nick, rs.password.as_deref()) {
                Ok(p) => {
                    log::info!("rejoining {room}");
                    fx.stanzas.push(Stanza::Presence(p));
                }
                Err(e) => log::warn!("cannot rejoin {room}: {e}"),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn presence(xml: &str) -> Presence {
        Presence::try_from(xml.parse::<Element>().unwrap()).unwrap()
    }

    fn message(xml: &str) -> Message {
        Message::try_from(xml.parse::<Element>().unwrap()).unwrap()
    }

    fn room() -> BareJid {
        BareJid::new("team@conference.localhost").unwrap()
    }

    fn joining(nick: &str) -> MucState {
        let mut s = MucState::default();
        s.rooms.insert(
            room(),
            RoomState {
                nick: nick.into(),
                ..RoomState::default()
            },
        );
        s
    }

    const SELF_CREATED: &str = "<presence xmlns='jabber:client' from='team@conference.localhost/alice' to='alice@localhost/desk'>\
        <x xmlns='http://jabber.org/protocol/muc#user'>\
          <item affiliation='owner' role='moderator' jid='alice@localhost/desk'/>\
          <status code='110'/><status code='201'/><status code='100'/></x></presence>";

    #[test]
    fn join_presence_asks_for_no_history() {
        let p = join_presence(&room(), "alice", None).unwrap();
        let el = Element::from(p);
        assert_eq!(el.attr("to"), Some("team@conference.localhost/alice"));
        let x = el.get_child("x", MUC).unwrap();
        assert_eq!(x.get_child("history", MUC).unwrap().attr("maxstanzas"), Some("0"));
        assert!(x.get_child("password", MUC).is_none());
        let p = join_presence(&room(), "alice", Some("s3cret")).unwrap();
        assert_eq!(Element::from(p).get_child("x", MUC).unwrap().get_child("password", MUC).unwrap().text(), "s3cret");
        assert!(join_presence(&room(), "", None).is_err());
    }

    #[test]
    fn others_then_self_presence_completes_the_join() {
        let mut s = joining("alice");
        let bob = presence(
            "<presence xmlns='jabber:client' from='team@conference.localhost/bob'>\
               <show>away</show>\
               <x xmlns='http://jabber.org/protocol/muc#user'><item affiliation='member' role='participant' jid='bob@localhost/phone'/></x></presence>",
        );
        let out = handle_presence(&mut s, &bob).unwrap();
        assert!(out.join.is_none());
        let e = &out.events[0];
        assert_eq!(e.kind, XmppEventKind::Occupant);
        assert_eq!(e.room.as_deref(), Some("team@conference.localhost"));
        assert_eq!(e.nick.as_deref(), Some("bob"));
        assert_eq!(e.real_jid.as_deref(), Some("bob@localhost"));
        assert_eq!(e.affiliation.as_deref(), Some("member"));
        assert_eq!(e.role.as_deref(), Some("participant"));
        assert_eq!(e.show.as_deref(), Some("away"));
        assert!(e.available);

        let out = handle_presence(&mut s, &presence(SELF_CREATED)).unwrap();
        let (r, joined) = out.join.unwrap();
        assert_eq!(r, room());
        let joined = joined.unwrap();
        assert!(joined.created && joined.joined);
        assert_eq!(joined.affiliation, "owner");
        assert_eq!(out.events[0].kind, XmppEventKind::RoomJoined);
        assert_eq!(out.events[0].items, ["110", "201", "100"]);
        assert_eq!(out.events[1].kind, XmppEventKind::Occupant);
        assert_eq!(s.occupants(&room()).len(), 2);

        // A second self-presence (a role change) is not a new join.
        let out = handle_presence(&mut s, &presence(SELF_CREATED)).unwrap();
        assert!(out.join.is_none());
        assert_eq!(out.events.len(), 1);
    }

    #[test]
    fn nick_conflict_fails_the_join() {
        let mut s = joining("alice");
        let err = presence(
            "<presence xmlns='jabber:client' type='error' from='team@conference.localhost/alice'>\
               <x xmlns='http://jabber.org/protocol/muc'/>\
               <error type='cancel'><conflict xmlns='urn:ietf:params:xml:ns:xmpp-stanzas'/></error></presence>",
        );
        let out = handle_presence(&mut s, &err).unwrap();
        let (_, result) = out.join.unwrap();
        assert!(matches!(result, Err(IqError::Stanza { ref condition, .. }) if condition == "conflict"));
        assert_eq!(out.events[0].kind, XmppEventKind::RoomJoinFailed);
        assert_eq!(out.events[0].text.as_deref(), Some("conflict"));
        assert!(s.rooms.is_empty(), "a failed join is forgotten");

        let mut s = joining("alice");
        let err = presence(
            "<presence xmlns='jabber:client' type='error' from='team@conference.localhost/alice'>\
               <error type='auth'><registration-required xmlns='urn:ietf:params:xml:ns:xmpp-stanzas'/></error></presence>",
        );
        let out = handle_presence(&mut s, &err).unwrap();
        assert_eq!(out.events[0].text.as_deref(), Some("registration-required"));
    }

    #[test]
    fn kicked_banned_destroyed_and_left() {
        for (xml, reason) in [
            ("<status code='110'/><status code='307'/>", "kicked"),
            ("<status code='110'/><status code='301'/>", "banned"),
            ("<status code='110'/><status code='321'/>", "affiliation"),
            ("<status code='110'/>", "left"),
            (
                "<status code='110'/><destroy jid='new@conference.localhost'><reason>moved</reason></destroy>",
                "destroyed",
            ),
            // ejabberd: no status 110 in the destroy notice.
            (
                "<destroy jid='new@conference.localhost'><reason>moved</reason></destroy>",
                "destroyed",
            ),
        ] {
            let mut s = joining("alice");
            handle_presence(&mut s, &presence(SELF_CREATED)).unwrap();
            let p = presence(&format!(
                "<presence xmlns='jabber:client' type='unavailable' from='team@conference.localhost/alice'>\
                   <x xmlns='http://jabber.org/protocol/muc#user'>\
                     <item affiliation='none' role='none'><actor nick='bob'/><reason>bye</reason></item>{xml}</x></presence>"
            ));
            let out = handle_presence(&mut s, &p).unwrap();
            let left = out.events.iter().find(|e| e.kind == XmppEventKind::RoomLeft).unwrap();
            assert_eq!(left.text.as_deref(), Some(reason));
            if reason == "destroyed" {
                assert_eq!(left.reason.as_deref(), Some("moved"));
                assert_eq!(left.ref_jid.as_deref(), Some("new@conference.localhost"));
            } else {
                assert_eq!(left.reason.as_deref(), Some("bye"));
                assert_eq!(left.to.as_deref(), Some("bob"), "the actor");
            }
            assert!(s.rooms.is_empty());
        }
    }

    #[test]
    fn nick_change_keeps_the_room() {
        let mut s = joining("alice");
        handle_presence(&mut s, &presence(SELF_CREATED)).unwrap();
        let p = presence(
            "<presence xmlns='jabber:client' type='unavailable' from='team@conference.localhost/alice'>\
               <x xmlns='http://jabber.org/protocol/muc#user'><item affiliation='owner' role='moderator' nick='ali'/>\
               <status code='303'/><status code='110'/></x></presence>",
        );
        let out = handle_presence(&mut s, &p).unwrap();
        assert_eq!(out.events.len(), 1);
        assert_eq!(out.events[0].text.as_deref(), Some("ali"));
        assert_eq!(s.rooms[&room()].nick, "ali");
        assert!(s.rooms[&room()].joined);
    }

    #[test]
    fn contact_presence_is_not_room_traffic() {
        let mut s = joining("alice");
        let p = presence("<presence xmlns='jabber:client' from='bob@localhost/phone'/>");
        assert!(handle_presence(&mut s, &p).is_none());
        // Room traffic for a room we left is dropped, not shown as a contact.
        let p = presence(
            "<presence xmlns='jabber:client' from='old@conference.localhost/bob'>\
               <x xmlns='http://jabber.org/protocol/muc#user'><item affiliation='none' role='participant'/></x></presence>",
        );
        let out = handle_presence(&mut s, &p).unwrap();
        assert!(out.events.is_empty());
    }

    #[test]
    fn ejabberd_mediated_invite_and_bounces() {
        let mut s = joining("alice");
        // ejabberd forwards a mediated invitation with a jabber:x:conference
        // element too; the inviter must come from muc#user, not the room.
        let forwarded = message(
            "<message xmlns='jabber:client' from='team@conference.localhost' to='bob@localhost' id='i9'>\
               <x xmlns='http://jabber.org/protocol/muc#user'><invite from='alice@localhost/laptop'>\
                 <reason>come</reason></invite></x>\
               <x xmlns='jabber:x:conference' jid='team@conference.localhost'/></message>",
        );
        let e = &handle_room_notice(&mut s, &forwarded).unwrap()[0];
        assert_eq!(e.kind, XmppEventKind::RoomInvite);
        assert_eq!(e.jid.as_deref(), Some("alice@localhost"));
        assert_eq!(e.namespace.as_deref(), Some(MUC_USER));
        assert_eq!(e.reason.as_deref(), Some("come"));
        // A refused invitation bounced back is not an invitation.
        let bounce = message(
            "<message xmlns='jabber:client' type='error' from='team@conference.localhost' to='alice@localhost' id='i8'>\
               <x xmlns='http://jabber.org/protocol/muc#user'><invite to='bob@localhost'/></x>\
               <error type='cancel'><not-allowed xmlns='urn:ietf:params:xml:ns:xmpp-stanzas'/></error></message>",
        );
        assert!(handle_room_notice(&mut s, &bounce).is_none());
    }

    #[test]
    fn invitations_subjects_and_notices() {
        let mut s = joining("alice");
        let direct = message(
            "<message xmlns='jabber:client' from='bob@localhost/phone' to='alice@localhost' id='i1'>\
               <x xmlns='jabber:x:conference' jid='team@conference.localhost' reason='join us'/></message>",
        );
        let e = &handle_room_notice(&mut s, &direct).unwrap()[0];
        assert_eq!(e.kind, XmppEventKind::RoomInvite);
        assert_eq!(e.room.as_deref(), Some("team@conference.localhost"));
        assert_eq!(e.jid.as_deref(), Some("bob@localhost"));
        assert_eq!(e.reason.as_deref(), Some("join us"));
        assert_eq!(e.namespace.as_deref(), Some(CONFERENCE));

        let mediated = message(
            "<message xmlns='jabber:client' from='other@conference.localhost' to='alice@localhost'>\
               <x xmlns='http://jabber.org/protocol/muc#user'><invite from='bob@localhost/phone'><reason>hi</reason></invite></x></message>",
        );
        let e = &handle_room_notice(&mut s, &mediated).unwrap()[0];
        assert_eq!(e.kind, XmppEventKind::RoomInvite);
        assert_eq!(e.room.as_deref(), Some("other@conference.localhost"));
        assert_eq!(e.jid.as_deref(), Some("bob@localhost"));
        assert_eq!(e.namespace.as_deref(), Some(MUC_USER));

        let subject = message(
            "<message xmlns='jabber:client' type='groupchat' from='team@conference.localhost/bob'>\
               <subject>Plans</subject></message>",
        );
        let e = &handle_room_notice(&mut s, &subject).unwrap()[0];
        assert_eq!(e.kind, XmppEventKind::RoomSubject);
        assert_eq!(e.text.as_deref(), Some("Plans"));
        assert_eq!(e.nick.as_deref(), Some("bob"));
        assert_eq!(s.rooms[&room()].subject.as_deref(), Some("Plans"));

        let config = message(
            "<message xmlns='jabber:client' type='groupchat' from='team@conference.localhost'>\
               <x xmlns='http://jabber.org/protocol/muc#user'><status code='104'/></x></message>",
        );
        let e = &handle_room_notice(&mut s, &config).unwrap()[0];
        assert_eq!(e.kind, XmppEventKind::RoomConfigChanged);
        assert_eq!(e.items, ["104"]);

        let affiliation = message(
            "<message xmlns='jabber:client' from='team@conference.localhost'>\
               <x xmlns='http://jabber.org/protocol/muc#user'><item affiliation='member' jid='carol@localhost'/></x></message>",
        );
        let e = &handle_room_notice(&mut s, &affiliation).unwrap()[0];
        assert_eq!(e.kind, XmppEventKind::RoomAffiliation);
        assert_eq!(e.real_jid.as_deref(), Some("carol@localhost"));
        assert_eq!(e.affiliation.as_deref(), Some("member"));

        // A normal groupchat message is not a notice.
        let chat = message(
            "<message xmlns='jabber:client' type='groupchat' from='team@conference.localhost/bob'><body>hi</body></message>",
        );
        assert!(handle_room_notice(&mut s, &chat).is_none());
    }

    #[test]
    fn groupchat_conversion_drops_receipts_and_markers() {
        let mut m = crate::message::outgoing_chat("m1".into(), Jid::from(room()), "hi".into());
        to_groupchat(&mut m);
        assert_eq!(m.type_, MessageType::Groupchat);
        assert!(!m.payloads.iter().any(|p| p.is("request", ns::RECEIPTS)));
        assert!(!m.payloads.iter().any(|p| p.is("markable", crate::message::CHAT_MARKERS)));
        assert_eq!(outgoing_origin_id(&m).as_deref(), Some("m1"));
    }

    #[test]
    fn annotate_marks_our_reflection_and_fills_the_real_jid() {
        let mut s = joining("alice");
        handle_presence(&mut s, &presence(SELF_CREATED)).unwrap();
        s.rooms.get_mut(&room()).unwrap().occupants.insert(
            "bob".into(),
            Occupant {
                nick: "bob".into(),
                real_jid: Some("bob@localhost".into()),
                ..Occupant::default()
            },
        );
        s.rooms.get_mut(&room()).unwrap().remember_sent("m1");
        let own = BareJid::new("alice@localhost").unwrap();
        let event = |nick: &str, origin: &str| {
            let mut e = XmppEvent::new(XmppEventKind::Message);
            e.groupchat = true;
            e.room = Some(room().to_string());
            e.nick = Some(nick.into());
            e.origin_id = Some(origin.into());
            e
        };
        let mut e = event("alice", "m1");
        annotate(&s, &own, &mut e, true);
        assert!(e.outgoing);
        assert_eq!(e.real_jid.as_deref(), Some("alice@localhost"));
        let mut e = event("bob", "b1");
        annotate(&s, &own, &mut e, true);
        assert!(!e.outgoing);
        assert_eq!(e.real_jid.as_deref(), Some("bob@localhost"));
        // Live, a sender's own claim to be someone else is replaced by what
        // the room says (bob posing as alice is still bob, not ours).
        let mut e = event("bob", "b2");
        e.real_jid = Some("alice@localhost".into());
        annotate(&s, &own, &mut e, true);
        assert!(!e.outgoing);
        assert_eq!(e.real_jid.as_deref(), Some("bob@localhost"));
        // An unknown nick live has no real JID at all.
        let mut e = event("mallory", "b3");
        e.real_jid = Some("alice@localhost".into());
        annotate(&s, &own, &mut e, true);
        assert!(!e.outgoing);
        assert_eq!(e.real_jid, None);
        // History: the archive's real JID decides.
        let mut e = event("alice-old", "x9");
        e.real_jid = Some("alice@localhost".into());
        annotate(&s, &own, &mut e, false);
        assert!(e.outgoing);
    }

    #[test]
    fn admin_requests_and_replies() {
        let el = affiliation_list_request("member");
        assert!(el.is("query", MUC_ADMIN));
        assert_eq!(el.get_child("item", MUC_ADMIN).unwrap().attr("affiliation"), Some("member"));
        let el = set_affiliation_request(&BareJid::new("bob@localhost").unwrap(), "none", Some("bye"));
        let item = el.get_child("item", MUC_ADMIN).unwrap();
        assert_eq!(item.attr("jid"), Some("bob@localhost"));
        assert_eq!(item.attr("affiliation"), Some("none"));
        assert_eq!(item.get_child("reason", MUC_ADMIN).unwrap().text(), "bye");
        let el = set_role_request("bob", "none", None);
        assert_eq!(el.get_child("item", MUC_ADMIN).unwrap().attr("nick"), Some("bob"));
        assert!(check_affiliation("member").is_ok() && check_affiliation("king").is_err());
        assert!(check_role("visitor").is_ok() && check_role("member").is_err());

        let reply: Element = "<query xmlns='http://jabber.org/protocol/muc#admin'>\
            <item affiliation='member' jid='bob@localhost' nick='bob'/>\
            <item affiliation='member' jid='carol@localhost/x'/>\
            <item affiliation='member'/></query>"
            .parse()
            .unwrap();
        let list = parse_affiliation_list(Some(reply)).unwrap();
        assert_eq!(list.len(), 2);
        assert_eq!(list[0].nick.as_deref(), Some("bob"));
        assert_eq!(list[1].jid, "carol@localhost");
        assert!(parse_affiliation_list(None).unwrap().is_empty());
    }

    #[test]
    fn config_form_read_and_submit() {
        let form: Element = "<query xmlns='http://jabber.org/protocol/muc#owner'>\
            <x xmlns='jabber:x:data' type='form'>\
              <field var='FORM_TYPE' type='hidden'><value>http://jabber.org/protocol/muc#roomconfig</value></field>\
              <field var='muc#roomconfig_roomname' type='text-single'><value>Old</value></field>\
              <field var='muc#roomconfig_persistentroom' type='boolean'><value>1</value></field>\
              <field var='muc#roomconfig_membersonly' type='boolean'><value>false</value></field>\
              <field var='muc#roomconfig_whois' type='list-single'><value>anyone</value></field>\
              <field var='mam' type='boolean'><value>1</value></field>\
            </x></query>"
            .parse()
            .unwrap();
        let c = parse_config(Some(form.clone())).unwrap();
        assert_eq!(c.name.as_deref(), Some("Old"));
        assert_eq!(c.persistent, Some(true));
        assert_eq!(c.members_only, Some(false));
        assert_eq!(c.non_anonymous, Some(true));
        assert_eq!(c.archiving, Some(true));
        assert_eq!(c.public, None, "not offered");

        let submit = config_submit(Some(&form), &RoomConfig::skylar_group(Some("New".into())));
        let x = submit.get_child("x", ns::DATA_FORMS).unwrap();
        assert_eq!(x.attr("type"), Some("submit"));
        let fields = form_fields(x);
        assert_eq!(fields["muc#roomconfig_roomname"], ["New"]);
        assert_eq!(fields["muc#roomconfig_membersonly"], ["1"]);
        assert_eq!(fields["mam"], ["1"]);
        assert!(!fields.contains_key("muc#roomconfig_publicroom"), "not offered, not sent");
        assert!(!fields.contains_key("muc#roomconfig_roomdesc"), "not set, not sent");
    }

    #[test]
    fn invitation_stanzas() {
        let m = direct_invite("d1".into(), &BareJid::new("bob@localhost").unwrap(), &room(), Some("hi"));
        let el = Element::from(m);
        let x = el.get_child("x", CONFERENCE).unwrap();
        assert_eq!(x.attr("jid"), Some("team@conference.localhost"));
        assert_eq!(x.attr("reason"), Some("hi"));
        let m = mediated_invite("i1".into(), &room(), &BareJid::new("bob@localhost").unwrap(), None);
        let el = Element::from(m);
        assert_eq!(el.attr("to"), Some("team@conference.localhost"));
        let invite = el.get_child("x", MUC_USER).unwrap().get_child("invite", MUC_USER).unwrap();
        assert_eq!(invite.attr("to"), Some("bob@localhost"));
        let m = subject_message("s1".into(), &room(), "Plans");
        assert_eq!(m.type_, MessageType::Groupchat);
        assert_eq!(m.subjects.values().next().map(String::as_str), Some("Plans"));
    }

    #[test]
    fn rejoin_after_a_fresh_session_only() {
        let shared = Arc::new(Shared::default());
        {
            let mut s = lock(&shared);
            *s = joining("alice");
            s.rooms.get_mut(&room()).unwrap().joined = true;
            s.rooms.insert(
                BareJid::new("gone@conference.localhost").unwrap(),
                RoomState {
                    nick: "alice".into(),
                    leaving: true,
                    ..RoomState::default()
                },
            );
        }
        let mut f = MucFeature::new(shared.clone());
        let mut fx = Effects::default();
        f.on_online(OnlineInfo { resumed: true, ..OnlineInfo::default() }, &mut fx);
        assert!(fx.stanzas.is_empty());
        f.on_online(OnlineInfo::default(), &mut fx);
        assert_eq!(fx.stanzas.len(), 1);
        let s = lock(&shared);
        assert_eq!(s.rooms.len(), 1, "a room being left is not rejoined");
        assert!(!s.rooms[&room()].joined);
    }
}
