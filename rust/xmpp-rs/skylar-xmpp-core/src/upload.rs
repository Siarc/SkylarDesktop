//! HTTP file upload (XEP-0363): find the upload service through service
//! discovery and request a slot. The slot gives a PUT URL (with headers to
//! send) and a GET URL to share.
//!
//! The HTTP PUT itself is left to the app: the core has no HTTP client, and
//! adding one (reqwest with rustls) would bring a second TLS and proxy
//! stack into every platform build, while each app already has a native
//! HTTP stack that follows the OS proxy and certificate settings. The app
//! also encrypts the file before uploading it.

use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::http_upload::{SlotRequest, SlotResult};
use tokio_xmpp::parsers::ns;

use crate::disco::DiscoInfo;

/// The server's upload service.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UploadService {
    pub jid: String,
    /// Largest file it accepts, in bytes, if it says.
    pub max_file_size: Option<u64>,
}

/// One header to send with the PUT.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UploadHeader {
    pub name: String,
    pub value: String,
}

/// Where to upload a file and where it can be fetched afterwards.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UploadSlot {
    /// HTTP PUT the file here, with `headers` and the content type and
    /// length given in the request.
    pub put_url: String,
    pub headers: Vec<UploadHeader>,
    /// Share this URL.
    pub get_url: String,
}

/// The upload service described by `info` of entity `jid`, if it is one.
pub(crate) fn service_from(jid: &str, info: &DiscoInfo) -> Option<UploadService> {
    info.has_feature(ns::HTTP_UPLOAD).then(|| UploadService {
        jid: jid.to_owned(),
        max_file_size: info
            .extension(ns::HTTP_UPLOAD, "max-file-size")
            .and_then(|v| v.parse().ok()),
    })
}

pub(crate) fn check_request(filename: &str, size: u64, service: &UploadService) -> Result<(), String> {
    if filename.is_empty() || filename.contains('/') || filename.chars().any(char::is_control) {
        return Err(format!("invalid file name: {filename:?}"));
    }
    if size == 0 {
        return Err("the file is empty".into());
    }
    if let Some(max) = service.max_file_size {
        if size > max {
            return Err(format!("the file is {size} bytes; the server accepts at most {max}"));
        }
    }
    Ok(())
}

pub(crate) fn slot_request(filename: &str, size: u64, content_type: Option<&str>) -> Element {
    SlotRequest {
        filename: filename.to_owned(),
        size,
        content_type: content_type.map(str::to_owned),
    }
    .into()
}

pub(crate) fn parse_slot(el: Option<Element>) -> Result<UploadSlot, String> {
    let el = el.ok_or("empty upload slot reply")?;
    let slot = SlotResult::try_from(el).map_err(|e| format!("bad upload slot: {e}"))?;
    let https = |u: &str| u.starts_with("https://") || u.starts_with("http://");
    if !https(&slot.put.url) || !https(&slot.get.url) {
        return Err("upload slot URLs must be HTTP(S)".into());
    }
    Ok(UploadSlot {
        put_url: slot.put.url,
        headers: slot
            .put
            .headers
            .into_iter()
            .map(|h| UploadHeader {
                name: h.name.as_str().to_owned(),
                value: h.value,
            })
            .collect(),
        get_url: slot.get.url,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::disco::parse_info;

    #[test]
    fn finds_the_service_and_its_limit() {
        let el: Element = "<query xmlns='http://jabber.org/protocol/disco#info'>\
            <identity category='store' type='file'/><feature var='urn:xmpp:http:upload:0'/>\
            <x xmlns='jabber:x:data' type='result'>\
              <field var='FORM_TYPE' type='hidden'><value>urn:xmpp:http:upload:0</value></field>\
              <field var='max-file-size'><value>1000</value></field></x></query>"
            .parse()
            .unwrap();
        let service = service_from("upload.localhost", &parse_info(Some(el)).unwrap()).unwrap();
        assert_eq!(service.max_file_size, Some(1000));
        assert!(check_request("a.bin", 1000, &service).is_ok());
        assert!(check_request("a.bin", 1001, &service).unwrap_err().contains("at most 1000"));
        assert!(check_request("../x", 1, &service).is_err());
        assert!(check_request("a", 0, &service).is_err());

        let other: Element = "<query xmlns='http://jabber.org/protocol/disco#info'><feature var='x'/></query>"
            .parse()
            .unwrap();
        assert!(service_from("conference.localhost", &parse_info(Some(other)).unwrap()).is_none());
    }

    #[test]
    fn request_and_slot() {
        let req = slot_request("photo.jpg", 2048, Some("image/jpeg"));
        assert!(req.is("request", ns::HTTP_UPLOAD));
        assert_eq!(req.attr("filename"), Some("photo.jpg"));
        assert_eq!(req.attr("size"), Some("2048"));
        assert_eq!(req.attr("content-type"), Some("image/jpeg"));

        let el: Element = "<slot xmlns='urn:xmpp:http:upload:0'>\
            <put url='https://upload.localhost/abc/photo.jpg'>\
              <header name='Expires'>Tue, 08 Dec 2026 10:00:00 GMT</header></put>\
            <get url='https://download.localhost/abc/photo.jpg'/></slot>"
            .parse()
            .unwrap();
        let slot = parse_slot(Some(el)).unwrap();
        assert_eq!(slot.put_url, "https://upload.localhost/abc/photo.jpg");
        assert_eq!(slot.get_url, "https://download.localhost/abc/photo.jpg");
        assert_eq!(
            slot.headers,
            [UploadHeader {
                name: "Expires".into(),
                value: "Tue, 08 Dec 2026 10:00:00 GMT".into()
            }]
        );
        let bad: Element = "<slot xmlns='urn:xmpp:http:upload:0'><put url='file:///etc/passwd'/><get url='https://x/y'/></slot>"
            .parse()
            .unwrap();
        assert!(parse_slot(Some(bad)).is_err());
    }
}
