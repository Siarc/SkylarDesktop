//! The multi-device envelope through the public API, with real randomness:
//! Alice (two devices) and Bob (two devices, later three) talk; tampering,
//! wrong recipients, replays, missing sessions, added and removed devices,
//! simultaneous session starts, reinstalls and restarts. Rust to Rust only.

use std::collections::HashMap;

use skylar_core::primitives::sha256;
use skylar_core::rng::OsRandom;
use skylar_core::v2::envelope::{self, MAX_CONTENT};
use skylar_core::v2::{
    verify_bundle, Device, Envelope, Recipient, ServedKey, Session, SessionRecord, KIND_MLKEM768, KIND_X25519,
};
use skylar_core::Error;

const T0: u64 = 1_765_000_000;

type Addr = (String, String);

fn addr(user: &str, device: &str) -> Addr {
    (user.to_string(), device.to_string())
}

/// Stands in for the key directory: bundles, one-time keys served once.
#[derive(Default)]
struct Directory {
    bundles: HashMap<Addr, Vec<u8>>,
    x25519: HashMap<Addr, Vec<ServedKey>>,
    mlkem: HashMap<Addr, Vec<ServedKey>>,
}

impl Directory {
    fn publish(&mut self, device: &mut Device) {
        let a = (
            String::from_utf8(device.user().to_vec()).unwrap(),
            String::from_utf8(device.device_id().to_vec()).unwrap(),
        );
        let x = device.new_batch(KIND_X25519, 3, &mut OsRandom).unwrap();
        let k = device.new_batch(KIND_MLKEM768, 3, &mut OsRandom).unwrap();
        self.bundles.insert(a.clone(), device.bundle().to_vec());
        self.x25519.insert(a.clone(), x.records);
        self.mlkem.insert(a, k.records);
    }

    fn devices(&self, user: &str) -> Vec<Addr> {
        let mut list: Vec<Addr> = self.bundles.keys().filter(|a| a.0 == user).cloned().collect();
        list.sort();
        list
    }

    fn remove(&mut self, a: &Addr) {
        self.bundles.remove(a);
    }
}

/// One device with its sessions and pinned signing keys, as an app keeps
/// them.
struct Client {
    device: Device,
    records: HashMap<Addr, SessionRecord>,
    pins: HashMap<Addr, Vec<u8>>,
}

impl Client {
    fn new(user: &str, device: &str, dir: &mut Directory) -> Client {
        let mut device = Device::create(user.as_bytes(), device.as_bytes(), T0, &mut OsRandom).unwrap();
        dir.publish(&mut device);
        Client { device, records: HashMap::new(), pins: HashMap::new() }
    }

    fn me(&self) -> Addr {
        (
            String::from_utf8(self.device.user().to_vec()).unwrap(),
            String::from_utf8(self.device.device_id().to_vec()).unwrap(),
        )
    }

    fn start(&mut self, peer: &Addr, dir: &mut Directory) -> Result<(), Error> {
        let bundle = dir.bundles.get(peer).ok_or(Error::NoSession)?.clone();
        let view =
            verify_bundle(&bundle, peer.0.as_bytes(), peer.1.as_bytes(), self.pins.get(peer).map(Vec::as_slice), T0)?;
        let otk_x = dir.x25519.get_mut(peer).and_then(Vec::pop);
        let otk_k = dir.mlkem.get_mut(peer).and_then(Vec::pop);
        let session =
            Session::initiate(&self.device, &view.content, otk_x.as_ref(), otk_k.as_ref(), T0, &mut OsRandom)?;
        self.pins.insert(peer.clone(), view.content.signing_key.clone());
        match self.records.get_mut(peer) {
            Some(r) => r.adopt(session),
            None => {
                self.records.insert(peer.clone(), SessionRecord::new(session));
            }
        }
        Ok(())
    }

    /// Encrypts for every device of `to` and every other device of our own
    /// account the directory lists, starting sessions where needed.
    fn send(&mut self, to: &str, text: &str, dir: &mut Directory) -> Vec<u8> {
        let me = self.me();
        let mut targets = dir.devices(to);
        targets.extend(dir.devices(&me.0).into_iter().filter(|a| *a != me));
        self.send_to(to, text, &targets, dir)
    }

    fn send_to(&mut self, conversation: &str, text: &str, targets: &[Addr], dir: &mut Directory) -> Vec<u8> {
        for t in targets {
            if !self.records.contains_key(t) {
                self.start(t, dir).unwrap();
            }
        }
        let me = self.me();
        let mut records: Vec<(Addr, SessionRecord)> =
            targets.iter().map(|t| (t.clone(), self.records.remove(t).unwrap())).collect();
        let mut recipients: Vec<Recipient<'_>> = records
            .iter_mut()
            .map(|(a, r)| Recipient { user: a.0.as_bytes(), device: a.1.as_bytes(), record: r })
            .collect();
        let blob = envelope::seal(
            me.0.as_bytes(),
            me.1.as_bytes(),
            conversation.as_bytes(),
            text.as_bytes(),
            &mut recipients,
            &mut OsRandom,
        )
        .unwrap();
        drop(recipients);
        self.records.extend(records);
        blob
    }

    /// Opens an envelope, fetching the sender's bundle when it starts a
    /// session. Returns the text and whether a session was started.
    fn receive(&mut self, blob: &[u8], dir: &Directory) -> Result<(String, bool), Error> {
        let env = Envelope::decode(blob)?;
        let sender = (
            String::from_utf8(env.sender_user.clone()).unwrap(),
            String::from_utf8(env.sender_device.clone()).unwrap(),
        );
        let record = self.records.get(&sender);
        let opened = match envelope::open(&env, &mut self.device, record, None, T0, &mut OsRandom) {
            Err(Error::InitiatorBundleNeeded) => {
                let bundle = dir.bundles.get(&sender).ok_or(Error::NoSession)?;
                let pin = self.pins.get(&sender).map(Vec::as_slice);
                // The initiator's bundle only supplies its long-term keys.
                let view = verify_bundle(bundle, sender.0.as_bytes(), sender.1.as_bytes(), pin, 0)?;
                let opened = envelope::open(&env, &mut self.device, record, Some(&view.content), T0, &mut OsRandom)?;
                self.pins.insert(sender.clone(), view.content.signing_key);
                opened
            }
            other => other?,
        };
        self.records.insert(sender, opened.record);
        Ok((String::from_utf8(opened.content.to_vec()).unwrap(), opened.new_session))
    }

    /// Everything this client stores, to compare before and after.
    fn snapshot(&self) -> Vec<u8> {
        let mut out = self.device.encode().unwrap().to_vec();
        let mut keys: Vec<&Addr> = self.records.keys().collect();
        keys.sort();
        for k in keys {
            out.extend_from_slice(&self.records[k].encode().unwrap());
        }
        out
    }

    /// Through storage and back.
    fn restart(self) -> Client {
        let device = Device::decode(&self.device.encode().unwrap()).unwrap();
        let records = self
            .records
            .iter()
            .map(|(k, r)| (k.clone(), SessionRecord::decode(&r.encode().unwrap()).unwrap()))
            .collect();
        Client { device, records, pins: self.pins }
    }
}

struct World {
    dir: Directory,
    alice: Client,
    alice2: Client,
    bob: Client,
    bob2: Client,
}

fn world() -> World {
    let mut dir = Directory::default();
    let alice = Client::new("alice@skylar", "desktop-1", &mut dir);
    let alice2 = Client::new("alice@skylar", "laptop-2", &mut dir);
    let bob = Client::new("bob@skylar", "phone-1", &mut dir);
    let bob2 = Client::new("bob@skylar", "desktop-1", &mut dir);
    World { dir, alice, alice2, bob, bob2 }
}

fn handshake_for(blob: &[u8], a: &Addr) -> bool {
    Envelope::decode(blob).unwrap().recipient(a.0.as_bytes(), a.1.as_bytes()).unwrap().handshake.is_some()
}

#[test]
fn first_message_reply_and_every_device() {
    let mut w = world();
    let m = w.alice.send("bob@skylar", "hi bob", &mut w.dir);
    let env = Envelope::decode(&m).unwrap();
    assert_eq!(env.recipients.len(), 3, "both of Bob's devices and Alice's laptop");
    assert_eq!(env.conversation, b"bob@skylar");
    assert!(env.recipients.iter().all(|r| r.handshake.is_some()));

    assert_eq!(w.bob.receive(&m, &w.dir).unwrap(), ("hi bob".into(), true));
    assert_eq!(w.bob2.receive(&m, &w.dir).unwrap(), ("hi bob".into(), true));
    assert_eq!(w.alice2.receive(&m, &w.dir).unwrap(), ("hi bob".into(), true));
    assert_eq!(w.bob.device.one_time_counts(), (2, 2), "one-time keys consumed");

    // Bob replies from his phone to Alice's devices and his desktop.
    let r = w.bob.send("alice@skylar", "hi alice", &mut w.dir);
    assert!(!handshake_for(&r, &addr("alice@skylar", "desktop-1")), "reply on the session Alice started");
    assert_eq!(w.alice.receive(&r, &w.dir).unwrap(), ("hi alice".into(), false));
    assert_eq!(w.alice2.receive(&r, &w.dir).unwrap(), ("hi alice".into(), true));
    assert_eq!(w.bob2.receive(&r, &w.dir).unwrap(), ("hi alice".into(), true));

    // Bob's phone replied, so Alice drops its handshake; the others haven't.
    let m = w.alice.send("bob@skylar", "how are you?", &mut w.dir);
    assert!(!handshake_for(&m, &addr("bob@skylar", "phone-1")));
    assert!(handshake_for(&m, &addr("bob@skylar", "desktop-1")));
    for c in [&mut w.bob, &mut w.bob2, &mut w.alice2] {
        assert_eq!(c.receive(&m, &w.dir).unwrap(), ("how are you?".into(), false));
    }

    for i in 0..10 {
        let text = format!("turn {i}");
        let m = if i % 2 == 0 {
            w.bob2.send("alice@skylar", &text, &mut w.dir)
        } else {
            w.alice2.send("bob@skylar", &text, &mut w.dir)
        };
        let readers: [&mut Client; 3] = if i % 2 == 0 {
            [&mut w.alice, &mut w.alice2, &mut w.bob]
        } else {
            [&mut w.bob, &mut w.bob2, &mut w.alice]
        };
        for c in readers {
            assert_eq!(c.receive(&m, &w.dir).unwrap().0, text);
        }
    }
}

#[test]
fn tampering_is_refused_without_state_change() {
    let mut w = world();
    let first = w.alice.send("bob@skylar", "start", &mut w.dir);
    w.bob.receive(&first, &w.dir).unwrap();
    let before = w.bob.snapshot();

    // Any flipped byte anywhere. (With one recipient every byte matters to
    // it; another device's entry is checked by that device, not by Bob.)
    let alone = w.alice.send_to("bob@skylar", "alone", &[addr("bob@skylar", "phone-1")], &mut w.dir);
    for i in 0..alone.len() {
        let mut bad = alone.clone();
        bad[i] ^= 0x20;
        assert!(w.bob.receive(&bad, &w.dir).is_err(), "byte {i}");
    }
    assert_eq!(w.bob.snapshot(), before, "flipped bytes changed state");
    assert_eq!(w.bob.receive(&alone, &w.dir).unwrap().0, "alone");

    let m = w.alice.send("bob@skylar", "secret", &mut w.dir);
    let before = w.bob.snapshot();
    let own_entry = {
        let env = Envelope::decode(&m).unwrap();
        env.recipient(b"bob@skylar", b"phone-1").unwrap().key_message.clone()
    };
    let at = m.windows(own_entry.len()).position(|w| w == own_entry.as_slice()).unwrap();
    for i in (0..at + own_entry.len()).filter(|i| *i < 81 || *i >= at).chain(m.len() - 200..m.len()) {
        let mut bad = m.clone();
        bad[i] ^= 0x20;
        assert!(w.bob.receive(&bad, &w.dir).is_err(), "byte {i}");
        assert_eq!(w.bob.snapshot(), before, "byte {i} changed state");
    }

    // Re-encoded with a changed header field.
    let env = Envelope::decode(&m).unwrap();
    let mut changes: Vec<Envelope> = Vec::new();
    let mut e = env.clone();
    e.conversation = b"carol@skylar".to_vec();
    changes.push(e);
    let mut e = env.clone();
    e.commitment[0] ^= 1;
    changes.push(e);
    let mut e = env.clone();
    e.recipients.retain(|r| r.user == b"bob@skylar"); // recipient list shortened
    changes.push(e);
    let mut e = env.clone();
    e.content = Envelope::decode(&first).unwrap().content; // another message's content
    changes.push(e);
    for (i, e) in changes.into_iter().enumerate() {
        assert_eq!(w.bob.receive(&e.encode().unwrap(), &w.dir).err(), Some(Error::Authentication), "change {i}");
        assert_eq!(w.bob.snapshot(), before, "change {i} changed state");
    }

    assert_eq!(w.bob.receive(&m, &w.dir).unwrap().0, "secret");
}

#[test]
fn wrong_recipient_is_refused() {
    let mut w = world();
    let m = w.alice.send("bob@skylar", "for bob", &mut w.dir);
    let mut carol = Client::new("carol@skylar", "desktop-1", &mut w.dir);
    assert_eq!(carol.receive(&m, &w.dir).err(), Some(Error::NotARecipient));

    // Bob's phone entry relabelled as his desktop's: the desktop can't use it.
    let mut env = Envelope::decode(&m).unwrap();
    let phone = env.recipient(b"bob@skylar", b"phone-1").unwrap().clone();
    for r in env.recipients.iter_mut() {
        if r.user == b"bob@skylar" && r.device == b"desktop-1" {
            r.handshake = phone.handshake.clone();
            r.key_message = phone.key_message.clone();
        }
    }
    let before = w.bob2.snapshot();
    assert!(w.bob2.receive(&env.encode().unwrap(), &w.dir).is_err());
    assert_eq!(w.bob2.snapshot(), before);

    // Alice can't read what she sent herself.
    assert_eq!(w.alice.receive(&m, &w.dir).err(), Some(Error::NotARecipient));
}

#[test]
fn replays_are_refused() {
    let mut w = world();
    let first = w.alice.send("bob@skylar", "one", &mut w.dir);
    w.bob.receive(&first, &w.dir).unwrap();
    let before = w.bob.snapshot();
    assert_eq!(w.bob.receive(&first, &w.dir).err(), Some(Error::OldMessage), "first message replayed");
    assert_eq!(w.bob.snapshot(), before);

    let second = w.alice.send("bob@skylar", "two", &mut w.dir);
    w.bob.receive(&second, &w.dir).unwrap();
    let before = w.bob.snapshot();
    assert_eq!(w.bob.receive(&second, &w.dir).err(), Some(Error::OldMessage));
    assert_eq!(w.bob.snapshot(), before);

    // Without its session the replayed first message can't start one again.
    w.bob.records.clear();
    assert_eq!(w.bob.receive(&first, &w.dir).err(), Some(Error::Replay));
}

#[test]
fn missing_session_and_missing_bundle() {
    let mut w = world();
    let first = w.alice.send("bob@skylar", "one", &mut w.dir);

    // Starting a session needs the sender's bundle; without it nothing changes.
    let env = Envelope::decode(&first).unwrap();
    let before = w.bob.snapshot();
    assert_eq!(
        envelope::open(&env, &mut w.bob.device, None, None, T0, &mut OsRandom).err(),
        Some(Error::InitiatorBundleNeeded)
    );
    assert_eq!(w.bob.snapshot(), before);

    // A bundle of someone else is refused.
    let carol = Client::new("carol@skylar", "desktop-1", &mut w.dir);
    let view = verify_bundle(carol.device.bundle(), b"carol@skylar", b"desktop-1", None, T0).unwrap();
    assert_eq!(
        envelope::open(&env, &mut w.bob.device, None, Some(&view.content), T0, &mut OsRandom).err(),
        Some(Error::WrongIdentity)
    );

    w.bob.receive(&first, &w.dir).unwrap();
    let reply = w.bob.send("alice@skylar", "two", &mut w.dir);
    w.alice.receive(&reply, &w.dir).unwrap();
    let third = w.alice.send("bob@skylar", "three", &mut w.dir);
    assert!(!handshake_for(&third, &addr("bob@skylar", "phone-1")));

    // Bob lost his sessions (restored from an old backup): no handshake, no session.
    w.bob.records.clear();
    assert_eq!(w.bob.receive(&third, &w.dir).err(), Some(Error::NoSession));

    // He starts over; Alice accepts the new session and both talk again.
    let fresh = w.bob.send_to("alice@skylar", "lost my sessions", &[addr("alice@skylar", "desktop-1")], &mut w.dir);
    assert_eq!(w.alice.receive(&fresh, &w.dir).unwrap(), ("lost my sessions".into(), true));
    let back = w.alice.send_to("bob@skylar", "welcome back", &[addr("bob@skylar", "phone-1")], &mut w.dir);
    assert_eq!(w.bob.receive(&back, &w.dir).unwrap(), ("welcome back".into(), false));
}

#[test]
fn devices_added_and_removed() {
    let mut w = world();
    let m = w.alice.send("bob@skylar", "hello", &mut w.dir);
    w.bob.receive(&m, &w.dir).unwrap();
    w.bob2.receive(&m, &w.dir).unwrap();

    // Bob links a tablet: Alice's next message includes it, with a handshake.
    let mut tablet = Client::new("bob@skylar", "tablet-3", &mut w.dir);
    let m = w.alice.send("bob@skylar", "with the tablet", &mut w.dir);
    assert_eq!(Envelope::decode(&m).unwrap().recipients.len(), 4);
    assert!(handshake_for(&m, &addr("bob@skylar", "tablet-3")));
    assert_eq!(tablet.receive(&m, &w.dir).unwrap(), ("with the tablet".into(), true));
    assert_eq!(w.bob.receive(&m, &w.dir).unwrap().0, "with the tablet");
    assert_eq!(w.bob2.receive(&m, &w.dir).unwrap().0, "with the tablet");

    // Bob unlinks his desktop: it disappears from the directory and gets nothing.
    w.dir.remove(&addr("bob@skylar", "desktop-1"));
    let m = w.alice.send("bob@skylar", "desktop gone", &mut w.dir);
    assert_eq!(w.bob2.receive(&m, &w.dir).err(), Some(Error::NotARecipient));
    assert_eq!(tablet.receive(&m, &w.dir).unwrap().0, "desktop gone");
    assert_eq!(w.bob.receive(&m, &w.dir).unwrap().0, "desktop gone");
}

#[test]
fn simultaneous_starts_converge() {
    let mut w = world();
    let alice_addr = addr("alice@skylar", "desktop-1");
    let bob_addr = addr("bob@skylar", "phone-1");
    // Both start a session at the same time; the messages cross.
    let from_alice = w.alice.send_to("bob@skylar", "hi from alice", std::slice::from_ref(&bob_addr), &mut w.dir);
    let from_bob = w.bob.send_to("alice@skylar", "hi from bob", std::slice::from_ref(&alice_addr), &mut w.dir);
    assert_eq!(w.bob.receive(&from_alice, &w.dir).unwrap(), ("hi from alice".into(), true));
    assert_eq!(w.alice.receive(&from_bob, &w.dir).unwrap(), ("hi from bob".into(), true));
    assert_eq!(w.alice.records[&bob_addr].sessions().len(), 2);

    // Each now sends on a different session; the record still reads both and
    // settles on one.
    for i in 0..6 {
        let text = format!("after the race {i}");
        if i % 2 == 0 {
            let m = w.alice.send_to("bob@skylar", &text, std::slice::from_ref(&bob_addr), &mut w.dir);
            assert_eq!(w.bob.receive(&m, &w.dir).unwrap().0, text);
        } else {
            let m = w.bob.send_to("alice@skylar", &text, std::slice::from_ref(&alice_addr), &mut w.dir);
            assert_eq!(w.alice.receive(&m, &w.dir).unwrap().0, text);
        }
    }
    // Both sides send on the same session now: no handshakes any more.
    let m = w.alice.send_to("bob@skylar", "settled", std::slice::from_ref(&bob_addr), &mut w.dir);
    assert!(!handshake_for(&m, &bob_addr));
    let m2 = w.bob.send_to("alice@skylar", "settled too", std::slice::from_ref(&alice_addr), &mut w.dir);
    assert!(!handshake_for(&m2, &alice_addr));
    w.bob.receive(&m, &w.dir).unwrap();
    w.alice.receive(&m2, &w.dir).unwrap();
}

#[test]
fn a_reinstalled_peer_needs_a_new_trust_decision() {
    let mut w = world();
    let m = w.alice.send("bob@skylar", "hello", &mut w.dir);
    w.bob.receive(&m, &w.dir).unwrap();

    // Bob reinstalls his phone: same ids, new keys.
    let bob_addr = addr("bob@skylar", "phone-1");
    let mut new_phone = Client::new("bob@skylar", "phone-1", &mut w.dir);
    assert_eq!(w.alice.start(&bob_addr, &mut w.dir).err(), Some(Error::SigningKeyChanged));

    // The new phone writes first: Alice refuses its handshake until she
    // accepts the new key.
    let hello = new_phone.send_to("alice@skylar", "new phone", &[addr("alice@skylar", "desktop-1")], &mut w.dir);
    let before = w.alice.snapshot();
    assert_eq!(w.alice.receive(&hello, &w.dir).err(), Some(Error::SigningKeyChanged));
    assert_eq!(w.alice.snapshot(), before);

    w.alice.pins.remove(&bob_addr); // Alice accepts the new safety number
    assert_eq!(w.alice.receive(&hello, &w.dir).unwrap(), ("new phone".into(), true));
    let m = w.alice.send_to("bob@skylar", "hi again", std::slice::from_ref(&bob_addr), &mut w.dir);
    assert_eq!(new_phone.receive(&m, &w.dir).unwrap().0, "hi again");
}

#[test]
fn survives_restarts() {
    let mut w = world();
    for i in 0..8 {
        let text = format!("message {i}");
        let m = if i % 2 == 0 {
            w.alice.send("bob@skylar", &text, &mut w.dir)
        } else {
            w.bob.send("alice@skylar", &text, &mut w.dir)
        };
        w = World {
            alice: w.alice.restart(),
            alice2: w.alice2.restart(),
            bob: w.bob.restart(),
            bob2: w.bob2.restart(),
            dir: w.dir,
        };
        let readers: [&mut Client; 3] = if i % 2 == 0 {
            [&mut w.bob, &mut w.bob2, &mut w.alice2]
        } else {
            [&mut w.alice, &mut w.alice2, &mut w.bob2]
        };
        for c in readers {
            assert_eq!(c.receive(&m, &w.dir).unwrap().0, text);
        }
    }
}

/// A malicious sender hands two devices different message keys for the
/// same content: the commitment check refuses the one that doesn't match.
#[test]
fn every_recipient_must_get_the_committed_key() {
    let mut w = world();
    let bob_addr = addr("bob@skylar", "phone-1");
    let honest = w.alice.send_to("bob@skylar", "hello", std::slice::from_ref(&bob_addr), &mut w.dir);
    let env = Envelope::decode(&honest).unwrap();

    // Alice re-encrypts a payload with another key but the right binding.
    let mut ad = b"SkylarEnvelope2".to_vec();
    for part in [env.sender_user.as_slice(), &env.sender_device, &env.conversation] {
        ad.extend_from_slice(&(part.len() as u16).to_be_bytes());
        ad.extend_from_slice(part);
    }
    ad.extend_from_slice(&env.commitment);
    ad.extend_from_slice(&1u32.to_be_bytes());
    for part in [b"bob@skylar".as_slice(), b"phone-1"] {
        ad.extend_from_slice(&(part.len() as u16).to_be_bytes());
        ad.extend_from_slice(part);
    }
    let session = w.alice.records.get_mut(&bob_addr).unwrap();
    let mut s = session.active().clone();
    let handshake = s.pending_handshake().unwrap().to_vec();
    ad.extend_from_slice(&(handshake.len() as u16).to_be_bytes());
    ad.extend_from_slice(&handshake);
    let mut payload = vec![7u8; 32];
    payload.extend_from_slice(&sha256(&ad)[..24]);
    let out = s.encrypt(&payload).unwrap();
    let mut forged = env.clone();
    forged.recipients[0].key_message = out.message;
    forged.recipients[0].handshake = out.handshake;
    assert_eq!(w.bob.receive(&forged.encode().unwrap(), &w.dir).err(), Some(Error::Authentication));
}

#[test]
fn limits_and_bad_input() {
    let mut w = world();
    let bob_addr = addr("bob@skylar", "phone-1");
    w.alice.start(&bob_addr, &mut w.dir).unwrap();
    let mut rec = w.alice.records.remove(&bob_addr).unwrap();
    let before = rec.encode().unwrap();
    let seal = |content: &[u8], recipients: &mut [Recipient<'_>]| {
        envelope::seal(b"alice@skylar", b"desktop-1", b"bob@skylar", content, recipients, &mut OsRandom)
    };

    let too_big = vec![0u8; MAX_CONTENT + 1];
    let mut r = [Recipient { user: b"bob@skylar", device: b"phone-1", record: &mut rec }];
    assert_eq!(seal(&too_big, &mut r).err(), Some(Error::InvalidLength));
    assert_eq!(seal(b"x", &mut []).err(), Some(Error::InvalidLength));
    // A record for another device than named.
    let mut r = [Recipient { user: b"bob@skylar", device: b"desktop-1", record: &mut rec }];
    assert_eq!(seal(b"x", &mut r).err(), Some(Error::WrongIdentity));
    // The sender itself.
    let mut r = [Recipient { user: b"alice@skylar", device: b"desktop-1", record: &mut rec }];
    assert_eq!(seal(b"x", &mut r).err(), Some(Error::Malformed));
    assert_eq!(*rec.encode().unwrap(), *before, "refused seals change nothing");

    // The largest content works.
    let mut r = [Recipient { user: b"bob@skylar", device: b"phone-1", record: &mut rec }];
    let big = seal(&vec![1u8; MAX_CONTENT], &mut r).unwrap();
    w.alice.records.insert(bob_addr.clone(), rec);
    assert_eq!(w.bob.receive(&big, &w.dir).unwrap().0.len(), MAX_CONTENT);

    // Structure checks on decode.
    let mut env = Envelope::decode(&big).unwrap();
    assert!(Envelope::decode(&big[..big.len() - 1]).is_err());
    let dup = env.recipients[0].clone();
    env.recipients.push(dup);
    assert!(env.encode().is_err(), "duplicate recipient");
    env.recipients.pop();
    env.recipients[0].device = b"desktop-1".to_vec();
    env.sender_device = b"desktop-1".to_vec();
    env.sender_user = b"bob@skylar".to_vec();
    assert!(env.encode().is_err(), "sender among the recipients");
    assert!(SessionRecord::decode(&[2, 0x22]).is_err());
}

/// A group-sized fan-out: one envelope for 40 member devices. A device
/// costs about 5.8 KB while its session is unconfirmed (handshake), about
/// 2.4 KB on a chain that carries a post-quantum step, and about 200 bytes
/// otherwise.
#[test]
fn group_sized_fan_out() {
    let mut dir = Directory::default();
    let mut alice = Client::new("alice@skylar", "desktop-1", &mut dir);
    let mut members: Vec<Client> =
        (0..40).map(|i| Client::new(&format!("member{}@skylar", i / 2), &format!("d{}", i % 2), &mut dir)).collect();
    let targets: Vec<Addr> = members.iter().map(Client::me).collect();

    let first = alice.send_to("room@groups.skylar", "welcome", &targets, &mut dir);
    for m in members.iter_mut() {
        assert_eq!(m.receive(&first, &dir).unwrap().0, "welcome");
    }
    let per_device = |blob: &[u8]| (blob.len() - 200) / targets.len();
    assert!((5_500..6_100).contains(&per_device(&first)), "first: {}", per_device(&first));

    for round in 0..2 {
        // Everyone replies to Alice, so her handshakes stop and her next
        // chain to each device starts; the first one carries a PQ step.
        for m in members.iter_mut() {
            let r = m.send_to("room@groups.skylar", "thanks", &[addr("alice@skylar", "desktop-1")], &mut dir);
            alice.receive(&r, &dir).unwrap();
        }
        let next = alice.send_to("room@groups.skylar", "the plan", &targets, &mut dir);
        let size = per_device(&next);
        if round == 0 {
            assert!((2_300..2_600).contains(&size), "with a PQ step: {size}");
        } else {
            assert!(size < 260, "steady state: {size}");
        }
        for m in members.iter_mut() {
            assert_eq!(m.receive(&next, &dir).unwrap().0, "the plan");
        }
    }
}
