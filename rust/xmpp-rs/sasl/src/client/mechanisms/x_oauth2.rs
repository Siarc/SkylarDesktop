//! Provides the SASL "X-OAUTH2" mechanism.
//!
//! This is the token mechanism used by ejabberd and formerly by Google Talk.
//! Its initial response is laid out like PLAIN's (`authzid NUL authcid NUL
//! token`, with an empty authzid), but carries an OAuth 2.0 access token
//! instead of a password. It is not Google's newer "XOAUTH2" mechanism.

use crate::client::{Mechanism, MechanismError};
use crate::common::{Credentials, Identity, Secret};
use alloc::string::String;
use alloc::vec::Vec;

/// A struct for the SASL X-OAUTH2 mechanism.
pub struct XOAuth2 {
    username: String,
    token: String,
}

impl XOAuth2 {
    /// Constructs a new struct for authenticating using the SASL X-OAUTH2 mechanism.
    ///
    /// It is recommended that instead you use a `Credentials` struct and turn it into the
    /// requested mechanism using `from_credentials`.
    pub fn new<N: Into<String>, T: Into<String>>(username: N, token: T) -> XOAuth2 {
        XOAuth2 {
            username: username.into(),
            token: token.into(),
        }
    }
}

impl Mechanism for XOAuth2 {
    fn name(&self) -> &str {
        "X-OAUTH2"
    }

    fn from_credentials(credentials: Credentials) -> Result<XOAuth2, MechanismError> {
        if let Secret::OAuth2Token(token) = credentials.secret {
            if let Identity::Username(username) = credentials.identity {
                Ok(XOAuth2::new(username, token))
            } else {
                Err(MechanismError::XOAuth2RequiresUsername)
            }
        } else {
            Err(MechanismError::XOAuth2RequiresToken)
        }
    }

    fn initial(&mut self) -> Vec<u8> {
        let mut auth = Vec::new();
        auth.push(0);
        auth.extend(self.username.bytes());
        auth.push(0);
        auth.extend(self.token.bytes());
        auth
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn initial_response_is_empty_authzid_username_and_token() {
        let creds = Credentials::default()
            .with_username("alice")
            .with_oauth2_token("t0k3n");
        let mut mechanism = XOAuth2::from_credentials(creds).unwrap();
        assert_eq!(mechanism.name(), "X-OAUTH2");
        assert_eq!(mechanism.initial(), b"\0alice\0t0k3n");
    }

    #[test]
    fn refuses_a_password() {
        let creds = Credentials::default()
            .with_username("alice")
            .with_password("pencil");
        assert_eq!(
            XOAuth2::from_credentials(creds).err(),
            Some(MechanismError::XOAuth2RequiresToken)
        );
    }

    #[test]
    fn refuses_no_secret() {
        let creds = Credentials::default().with_username("alice");
        assert_eq!(
            XOAuth2::from_credentials(creds).err(),
            Some(MechanismError::XOAuth2RequiresToken)
        );
    }

    #[test]
    fn requires_a_username() {
        let creds = Credentials::default().with_oauth2_token("t0k3n");
        assert_eq!(
            XOAuth2::from_credentials(creds).err(),
            Some(MechanismError::XOAuth2RequiresUsername)
        );
    }

    #[test]
    fn password_mechanisms_refuse_a_token() {
        use crate::client::mechanisms::{Anonymous, Plain};

        let creds = Credentials::default()
            .with_username("alice")
            .with_oauth2_token("t0k3n");
        assert_eq!(
            Plain::from_credentials(creds.clone()).err(),
            Some(MechanismError::PlainRequiresPlaintextPassword)
        );
        assert_eq!(
            Anonymous::from_credentials(creds.clone()).err(),
            Some(MechanismError::AnonymousRequiresNoCredentials)
        );
        #[cfg(feature = "scram")]
        {
            use crate::client::mechanisms::Scram;
            use crate::common::scram::{Sha1, Sha256};
            assert_eq!(
                Scram::<Sha1>::from_credentials(creds.clone()).err(),
                Some(MechanismError::ScramRequiresPassword)
            );
            assert_eq!(
                Scram::<Sha256>::from_credentials(creds).err(),
                Some(MechanismError::ScramRequiresPassword)
            );
        }
    }
}
