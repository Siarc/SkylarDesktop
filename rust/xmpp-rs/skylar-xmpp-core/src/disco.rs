//! Service discovery queries (XEP-0030). Our own disco#info answer and
//! XEP-0115 caps live in `router.rs`.

use tokio_xmpp::minidom::Element;
use tokio_xmpp::parsers::data_forms::DataForm;
use tokio_xmpp::parsers::disco::{DiscoInfoQuery, DiscoInfoResult, DiscoItemsQuery, DiscoItemsResult};

/// One identity of an entity.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoIdentity {
    /// e.g. `server`, `client`, `store`, `conference`.
    pub category: String,
    /// e.g. `im`, `pc`, `file`, `text`.
    pub kind: String,
    pub name: Option<String>,
}

/// What an entity is and supports.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoInfo {
    pub identities: Vec<DiscoIdentity>,
    pub features: Vec<String>,
    /// XEP-0128 extension fields as `FORM_TYPE#var=value` (one entry per
    /// value), e.g. `urn:xmpp:http:upload:0#max-file-size=104857600`.
    pub extensions: Vec<String>,
}

impl DiscoInfo {
    pub fn has_feature(&self, var: &str) -> bool {
        self.features.iter().any(|f| f == var)
    }

    /// The first value of extension field `var` in form `form_type`.
    pub fn extension(&self, form_type: &str, var: &str) -> Option<&str> {
        let prefix = format!("{form_type}#{var}=");
        self.extensions.iter().find_map(|e| e.strip_prefix(&prefix))
    }
}

/// One item of an entity (a service, a room, a node).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DiscoItem {
    pub jid: String,
    pub node: Option<String>,
    pub name: Option<String>,
}

pub(crate) fn info_request(node: Option<&str>) -> Element {
    DiscoInfoQuery {
        node: node.map(str::to_owned),
    }
    .into()
}

pub(crate) fn items_request(node: Option<&str>) -> Element {
    DiscoItemsQuery {
        node: node.map(str::to_owned),
        rsm: None,
    }
    .into()
}

fn extensions(forms: &[DataForm]) -> Vec<String> {
    let mut out = Vec::new();
    for form in forms {
        let Some(form_type) = form.form_type() else { continue };
        for field in &form.fields {
            let Some(var) = field.var.as_deref() else { continue };
            if var == "FORM_TYPE" {
                continue;
            }
            for value in &field.values {
                out.push(format!("{form_type}#{var}={value}"));
            }
        }
    }
    out
}

pub(crate) fn parse_info(el: Option<Element>) -> Result<DiscoInfo, String> {
    let el = el.ok_or("empty disco#info reply")?;
    let info = DiscoInfoResult::try_from(el).map_err(|e| format!("bad disco#info: {e}"))?;
    Ok(DiscoInfo {
        identities: info
            .identities
            .iter()
            .map(|i| DiscoIdentity {
                category: i.category.clone(),
                kind: i.type_.clone(),
                name: i.name.clone(),
            })
            .collect(),
        features: info.features.iter().cloned().collect(),
        extensions: extensions(&info.extensions),
    })
}

pub(crate) fn parse_items(el: Option<Element>) -> Result<Vec<DiscoItem>, String> {
    let Some(el) = el else { return Ok(vec![]) };
    let items = DiscoItemsResult::try_from(el).map_err(|e| format!("bad disco#items: {e}"))?;
    Ok(items
        .items
        .iter()
        .map(|i| DiscoItem {
            jid: i.jid.to_string(),
            node: i.node.clone(),
            name: i.name.clone(),
        })
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio_xmpp::parsers::ns;

    #[test]
    fn parses_server_info_with_extensions() {
        let el: Element = "<query xmlns='http://jabber.org/protocol/disco#info'>\
            <identity category='store' type='file' name='HTTP File Upload'/>\
            <feature var='urn:xmpp:http:upload:0'/>\
            <x xmlns='jabber:x:data' type='result'>\
              <field var='FORM_TYPE' type='hidden'><value>urn:xmpp:http:upload:0</value></field>\
              <field var='max-file-size'><value>104857600</value></field></x></query>"
            .parse()
            .unwrap();
        let info = parse_info(Some(el)).unwrap();
        assert_eq!(info.identities[0].category, "store");
        assert_eq!(info.identities[0].kind, "file");
        assert!(info.has_feature(ns::HTTP_UPLOAD));
        assert_eq!(info.extension(ns::HTTP_UPLOAD, "max-file-size"), Some("104857600"));
        assert!(parse_info(None).is_err());
    }

    #[test]
    fn parses_items() {
        let el: Element = "<query xmlns='http://jabber.org/protocol/disco#items'>\
            <item jid='upload.localhost'/><item jid='conference.localhost' name='Chatrooms'/>\
            <item jid='localhost' node='announce'/></query>"
            .parse()
            .unwrap();
        let items = parse_items(Some(el)).unwrap();
        assert_eq!(items.len(), 3);
        assert_eq!(items[1].name.as_deref(), Some("Chatrooms"));
        assert_eq!(items[2].node.as_deref(), Some("announce"));
        assert!(info_request(Some("n")).is("query", ns::DISCO_INFO));
        assert!(items_request(None).is("query", ns::DISCO_ITEMS));
    }
}
