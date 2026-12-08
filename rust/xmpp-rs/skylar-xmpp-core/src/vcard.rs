//! Profiles and avatars with vCard-temp (XEP-0054) and avatar hashes in
//! presence (XEP-0153).
//!
//! Why vCard-temp rather than PEP avatars (XEP-0084): the dev ejabberd runs
//! mod_vcard with mod_vcard_xupdate, which puts the avatar hash into every
//! presence we send, so contacts learn about a new avatar without PEP
//! notifications (+notify caps, per-node access models); one IQ gets and
//! sets name and photo together; xmpp-parsers covers both equally thinly
//! (XEP-0084 `avatar` has metadata/data types but no publish helpers). A
//! move to XEP-0084 later only changes this module and the `AvatarChanged`
//! source.

use base64::Engine;
use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::ns;

/// The parts of a profile Skylar uses. Other vCard fields are kept as they
/// are when ours is updated.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct VCard {
    /// `FN`.
    pub full_name: Option<String>,
    /// `NICKNAME`.
    pub nickname: Option<String>,
    /// MIME type of the photo, e.g. `image/jpeg`.
    pub photo_type: Option<String>,
    /// The photo itself (decoded `BINVAL`).
    pub photo: Option<Vec<u8>>,
}

/// Largest photo we put into our vCard; ejabberd's default vCard limit is
/// far below the stanza limit, so keep avatars small (it is a thumbnail).
pub const MAX_PHOTO_BYTES: usize = 48 * 1024;

pub(crate) fn request() -> Element {
    Element::builder("vCard", ns::VCARD).build()
}

fn child_text(el: &Element, name: &str) -> Option<String> {
    el.get_child(name, ns::VCARD)
        .map(|c| c.text().trim().to_owned())
        .filter(|t| !t.is_empty())
}

/// Parses a vCard reply (`None` or an empty element: no vCard yet).
pub(crate) fn parse(el: Option<&Element>) -> Result<VCard, String> {
    let Some(el) = el else { return Ok(VCard::default()) };
    if !el.is("vCard", ns::VCARD) {
        return Err("not a vCard".into());
    }
    let mut card = VCard {
        full_name: child_text(el, "FN"),
        nickname: child_text(el, "NICKNAME"),
        ..VCard::default()
    };
    if let Some(photo) = el.get_child("PHOTO", ns::VCARD) {
        card.photo_type = child_text(photo, "TYPE");
        if let Some(binval) = child_text(photo, "BINVAL") {
            let clean: String = binval.chars().filter(|c| !c.is_whitespace()).collect();
            card.photo = Some(
                base64::engine::general_purpose::STANDARD
                    .decode(clean)
                    .map_err(|e| format!("bad vCard photo: {e}"))?,
            );
        }
    }
    Ok(card)
}

/// Our vCard for a vCard set: `current` (the stored one, if any) with FN,
/// NICKNAME and PHOTO replaced by `card` (a `None` field removes it), every
/// other field kept.
pub(crate) fn updated(current: Option<&Element>, card: &VCard) -> Result<Element, String> {
    if card.photo.as_ref().is_some_and(|p| p.len() > MAX_PHOTO_BYTES) {
        return Err(format!("the photo is larger than {MAX_PHOTO_BYTES} bytes"));
    }
    let mut out = Element::builder("vCard", ns::VCARD).build();
    if let Some(current) = current {
        for child in current.children() {
            if !(child.ns() == ns::VCARD && matches!(child.name(), "FN" | "NICKNAME" | "PHOTO")) {
                out.append_child(child.clone());
            }
        }
    }
    let text = |name: &str, value: &str| Element::builder(name, ns::VCARD).append(value).build();
    if let Some(name) = card.full_name.as_deref().filter(|n| !n.is_empty()) {
        out.append_child(text("FN", name));
    }
    if let Some(nick) = card.nickname.as_deref().filter(|n| !n.is_empty()) {
        out.append_child(text("NICKNAME", nick));
    }
    if let Some(photo) = card.photo.as_ref().filter(|p| !p.is_empty()) {
        let mut el = Element::builder("PHOTO", ns::VCARD).build();
        el.append_child(text("TYPE", card.photo_type.as_deref().unwrap_or("image/jpeg")));
        el.append_child(text("BINVAL", &base64::engine::general_purpose::STANDARD.encode(photo)));
        out.append_child(el);
    }
    Ok(out)
}

/// The XEP-0153 hash of a photo: SHA-1 in lowercase hex.
pub(crate) fn photo_hash(photo: &[u8]) -> String {
    let digest = ring::digest::digest(&ring::digest::SHA1_FOR_LEGACY_USE_ONLY, photo);
    digest.as_ref().iter().map(|b| format!("{b:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const STORED: &str = "<vCard xmlns='vcard-temp'><FN>Alice A.</FN><NICKNAME>al</NICKNAME>\
        <EMAIL><USERID>alice@example.com</USERID></EMAIL>\
        <PHOTO><TYPE>image/png</TYPE><BINVAL>iVBO\nRw0K</BINVAL></PHOTO></vCard>";

    #[test]
    fn parses_name_nickname_and_photo() {
        let el: Element = STORED.parse().unwrap();
        let card = parse(Some(&el)).unwrap();
        assert_eq!(card.full_name.as_deref(), Some("Alice A."));
        assert_eq!(card.nickname.as_deref(), Some("al"));
        assert_eq!(card.photo_type.as_deref(), Some("image/png"));
        assert_eq!(card.photo.as_deref(), Some(&[0x89, b'P', b'N', b'G', 0x0d, 0x0a][..]));
        assert_eq!(parse(None).unwrap(), VCard::default());
        let empty: Element = "<vCard xmlns='vcard-temp'/>".parse().unwrap();
        assert_eq!(parse(Some(&empty)).unwrap(), VCard::default());
    }

    #[test]
    fn update_keeps_other_fields() {
        let el: Element = STORED.parse().unwrap();
        let card = VCard {
            full_name: Some("Alice B.".into()),
            nickname: None,
            photo_type: Some("image/jpeg".into()),
            photo: Some(vec![1, 2, 3]),
        };
        let out = updated(Some(&el), &card).unwrap();
        assert!(out.has_child("EMAIL", ns::VCARD), "unknown fields kept");
        assert!(!out.has_child("NICKNAME", ns::VCARD), "None removes");
        assert_eq!(parse(Some(&out)).unwrap(), card);
        assert_eq!(out.children().filter(|c| c.name() == "PHOTO").count(), 1);
        let big = VCard {
            photo: Some(vec![0; MAX_PHOTO_BYTES + 1]),
            ..VCard::default()
        };
        assert!(updated(None, &big).is_err());
    }

    #[test]
    fn photo_hash_is_sha1_hex() {
        assert_eq!(photo_hash(b"abc"), "a9993e364706816aba3e25717850c26c9cd0d89d");
    }
}
