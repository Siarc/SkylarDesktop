//! End-to-end conversations through the app-facing API (`Device`, `Session`)
//! with real randomness: two devices start a session over a key directory,
//! talk, survive restarts, loss, reordering, duplicates and tampering, and
//! rotate keys. Rust to Rust only.

use skylar_core::rng::{OsRandom, Random};
use skylar_core::v2::device::{PREKEY_ROTATION, SEALED_ROTATION};
use skylar_core::v2::{verify_bundle, Device, Outgoing, ServedKey, Session, KIND_MLKEM768, KIND_X25519};
use skylar_core::{Error, Result};

const T0: u64 = 1_765_000_000;

/// A tiny xorshift so the shuffle tests are reproducible; protocol
/// randomness always comes from `OsRandom`.
struct Shuffle(u64);

impl Shuffle {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        self.0
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next() % n as u64) as usize
    }
}

/// Stands in for the key directory: holds a device's bundle and serves each
/// one-time key once.
struct Directory {
    bundle: Vec<u8>,
    x25519: Vec<ServedKey>,
    mlkem: Vec<ServedKey>,
}

impl Directory {
    fn publish(device: &mut Device, count: u16) -> Directory {
        let mut rng = OsRandom;
        let x = device.new_batch(KIND_X25519, count, &mut rng).unwrap();
        let k = device.new_batch(KIND_MLKEM768, count, &mut rng).unwrap();
        Directory { bundle: device.bundle().to_vec(), x25519: x.records, mlkem: k.records }
    }

    fn fetch(&mut self) -> (Vec<u8>, Option<ServedKey>, Option<ServedKey>) {
        (self.bundle.clone(), self.x25519.pop(), self.mlkem.pop())
    }
}

fn device(user: &str) -> Device {
    Device::create(user.as_bytes(), b"desktop-1", T0, &mut OsRandom).unwrap()
}

/// Alice fetches Bob's keys, starts a session and sends `first`; Bob accepts.
fn connect(alice: &Device, bob: &mut Device, dir: &mut Directory, first: &[u8]) -> (Session, Session) {
    let (bundle, otk_x, otk_k) = dir.fetch();
    let bob_view = verify_bundle(&bundle, b"bob@skylar", b"desktop-1", None, T0).unwrap();
    assert!(bob_view.first_use);
    let mut a = Session::initiate(alice, &bob_view.content, otk_x.as_ref(), otk_k.as_ref(), T0, &mut OsRandom).unwrap();
    let out = a.encrypt(first).unwrap();
    let handshake = out.handshake.clone().expect("first message carries the handshake");

    // Bob looks up Alice's bundle in the directory too.
    let alice_view = verify_bundle(alice.bundle(), b"alice@skylar", b"desktop-1", None, T0).unwrap();
    let (b, pt) = bob.accept(&alice_view.content, &handshake, &out.message, T0, &mut OsRandom).unwrap();
    assert_eq!(&*pt, first);
    (a, b)
}

fn setup() -> (Device, Device, Directory) {
    let alice = device("alice@skylar");
    let mut bob = device("bob@skylar");
    let dir = Directory::publish(&mut bob, 5);
    (alice, bob, dir)
}

fn send(s: &mut Session, text: &str) -> Outgoing {
    s.encrypt(text.as_bytes()).unwrap()
}

fn recv(s: &mut Session, out: &Outgoing, now: u64) -> Result<String> {
    s.decrypt(&out.message, now, &mut OsRandom).map(|p| String::from_utf8(p.to_vec()).unwrap())
}

#[test]
fn two_devices_talk() {
    let (alice, mut bob, mut dir) = setup();
    let (mut a, mut b) = connect(&alice, &mut bob, &mut dir, b"hi bob");
    assert_eq!(bob.one_time_counts(), (4, 4), "one-time keys consumed");

    // Until Bob replies, Alice keeps attaching the handshake.
    let m = send(&mut a, "still there?");
    assert!(m.handshake.is_some());
    assert_eq!(recv(&mut b, &m, T0).unwrap(), "still there?");

    let r = send(&mut b, "hi alice");
    assert!(r.handshake.is_none(), "responders never carry a handshake");
    assert_eq!(recv(&mut a, &r, T0).unwrap(), "hi alice");
    let m = send(&mut a, "after the reply");
    assert!(m.handshake.is_none(), "handshake dropped once Bob replied");
    assert_eq!(recv(&mut b, &m, T0).unwrap(), "after the reply");

    for i in 0..20 {
        let text = format!("ping {i}");
        let m = if i % 3 == 0 { send(&mut b, &text) } else { send(&mut a, &text) };
        let got = if i % 3 == 0 { recv(&mut a, &m, T0) } else { recv(&mut b, &m, T0) };
        assert_eq!(got.unwrap(), text);
    }
}

#[test]
fn works_without_one_time_keys() {
    let alice = device("alice@skylar");
    let mut bob = device("bob@skylar");
    let mut dir = Directory { bundle: bob.bundle().to_vec(), x25519: vec![], mlkem: vec![] };
    let (mut a, mut b) = connect(&alice, &mut bob, &mut dir, b"last-resort keys only");
    let r = send(&mut b, "ok");
    assert_eq!(recv(&mut a, &r, T0).unwrap(), "ok");
    let m = send(&mut a, "ok too");
    assert_eq!(recv(&mut b, &m, T0).unwrap(), "ok too");
}

#[test]
fn survives_restarts() {
    let (alice, mut bob, mut dir) = setup();
    let (a, b) = connect(&alice, &mut bob, &mut dir, b"hello");

    // Everything goes through storage and back between messages.
    let mut a_blob = a.encode().unwrap();
    let mut b_blob = b.encode().unwrap();
    let bob_blob = bob.encode().unwrap();
    let bob = Device::decode(&bob_blob).unwrap();
    assert_eq!(bob.bundle(), dir.bundle.as_slice());
    assert_eq!(&*bob.encode().unwrap(), &*bob_blob, "device round trip");

    for i in 0..60 {
        let mut a = Session::decode(&a_blob).unwrap();
        let mut b = Session::decode(&b_blob).unwrap();
        let text = format!("message {i}");
        if i % 2 == 0 {
            let m = send(&mut a, &text);
            assert_eq!(recv(&mut b, &m, T0 + i).unwrap(), text);
        } else {
            let m = send(&mut b, &text);
            assert_eq!(recv(&mut a, &m, T0 + i).unwrap(), text);
        }
        a_blob = a.encode().unwrap();
        b_blob = b.encode().unwrap();
    }
}

#[test]
fn out_of_order_loss_and_duplicates() {
    let (alice, mut bob, mut dir) = setup();
    let (mut a, mut b) = connect(&alice, &mut bob, &mut dir, b"start");
    let r = send(&mut b, "go");
    recv(&mut a, &r, T0).unwrap();

    let mut rng = Shuffle(0x5eed);
    for round in 0..6 {
        // A burst from each side, delivered shuffled, with some lost and some
        // delivered twice.
        let mut to_b: Vec<(String, Outgoing)> =
            (0..15).map(|i| format!("a{round}.{i}")).map(|t| (t.clone(), send(&mut a, &t))).collect();
        let mut to_a: Vec<(String, Outgoing)> =
            (0..15).map(|i| format!("b{round}.{i}")).map(|t| (t.clone(), send(&mut b, &t))).collect();
        for list in [&mut to_b, &mut to_a] {
            for i in (1..list.len()).rev() {
                let j = rng.below(i + 1);
                list.swap(i, j);
            }
        }
        for (receiver, list) in [(&mut b, &to_b), (&mut a, &to_a)] {
            let mut opened = std::collections::HashSet::new();
            for (text, m) in list.iter() {
                if rng.below(5) == 0 {
                    continue; // lost
                }
                assert_eq!(recv(receiver, m, T0).unwrap(), *text);
                assert!(opened.insert(text.clone()));
                if rng.below(4) == 0 {
                    // A duplicate is refused and changes nothing.
                    let before = receiver.encode().unwrap();
                    assert!(recv(receiver, m, T0).is_err(), "duplicate {text}");
                    assert_eq!(*receiver.encode().unwrap(), *before);
                }
            }
        }
    }
}

#[test]
fn tampering_is_refused_without_state_change() {
    let (alice, mut bob, mut dir) = setup();
    let (mut a, mut b) = connect(&alice, &mut bob, &mut dir, b"start");
    let m = send(&mut a, "secret");
    let before = b.encode().unwrap();
    for i in [2, 10, m.message.len() / 2, m.message.len() - 1] {
        let mut bad = m.message.clone();
        bad[i] ^= 0x40;
        assert!(b.decrypt(&bad, T0, &mut OsRandom).is_err(), "byte {i}");
        assert_eq!(*b.encode().unwrap(), *before, "byte {i} changed state");
    }
    assert_eq!(recv(&mut b, &m, T0).unwrap(), "secret");
    // Alice can't read her own message.
    let m2 = send(&mut a, "mine");
    assert!(recv(&mut a, &m2, T0).is_err());
}

#[test]
fn handshake_replay_and_wrong_sender_are_refused() {
    let (alice, mut bob, mut dir) = setup();
    let (bundle, otk_x, otk_k) = dir.fetch();
    let bob_view = verify_bundle(&bundle, b"bob@skylar", b"desktop-1", None, T0).unwrap();
    let mut a = Session::initiate(&alice, &bob_view.content, otk_x.as_ref(), otk_k.as_ref(), T0, &mut OsRandom).unwrap();
    let out = a.encrypt(b"once").unwrap();
    let hs = out.handshake.clone().unwrap();
    let alice_view = verify_bundle(alice.bundle(), b"alice@skylar", b"desktop-1", None, T0).unwrap();

    // Someone else claims to be the initiator: refused, nothing consumed.
    let mallory = device("mallory@skylar");
    let mallory_view = verify_bundle(mallory.bundle(), b"mallory@skylar", b"desktop-1", None, T0).unwrap();
    assert_eq!(
        bob.accept(&mallory_view.content, &hs, &out.message, T0, &mut OsRandom).err(),
        Some(Error::WrongInitiator)
    );
    assert_eq!(bob.one_time_counts(), (5, 5));

    bob.accept(&alice_view.content, &hs, &out.message, T0, &mut OsRandom).unwrap();
    assert_eq!(bob.accept(&alice_view.content, &hs, &out.message, T0, &mut OsRandom).err(), Some(Error::Replay));
}

#[test]
fn a_changed_signing_key_is_flagged() {
    let bob = device("bob@skylar");
    let pinned = bob.signing_public().to_vec();
    let bob_again = device("bob@skylar"); // reinstall: new keys
    assert_eq!(
        verify_bundle(bob_again.bundle(), b"bob@skylar", b"desktop-1", Some(&pinned), T0).err(),
        Some(Error::SigningKeyChanged)
    );
    assert_eq!(
        verify_bundle(bob.bundle(), b"eve@skylar", b"desktop-1", None, T0).err(),
        Some(Error::WrongIdentity)
    );
    verify_bundle(bob.bundle(), b"bob@skylar", b"desktop-1", Some(&pinned), T0).unwrap();
}

#[test]
fn post_quantum_steps_happen_and_old_messages_still_open() {
    let (alice, mut bob, mut dir) = setup();
    let (mut a, mut b) = connect(&alice, &mut bob, &mut dir, b"start");
    let mut now = T0;
    let mut pq_steps = 0;
    let mut held_back = Vec::new();
    for turn in 0..40 {
        // Long one-sided runs push past 50 messages; time jumps past 24 h.
        let run = if turn % 5 == 0 { 55 } else { 3 };
        let (sender, receiver) = if turn % 2 == 0 { (&mut a, &mut b) } else { (&mut b, &mut a) };
        for i in 0..run {
            let text = format!("t{turn}.{i}");
            let m = send(sender, &text);
            if m.message.len() > 2000 && i == 0 {
                pq_steps += 1; // a header carrying the PQ step (+2,280 bytes)
            }
            if i == 1 && turn % 7 == 0 {
                held_back.push((text, m)); // delivered much later
                continue;
            }
            assert_eq!(recv(receiver, &m, now).unwrap(), text);
        }
        if turn % 9 == 0 {
            now += 90_000;
        }
    }
    assert!(pq_steps >= 4, "PQ steps seen: {pq_steps}");
    // Late messages from old chains still open once each.
    for (text, m) in held_back {
        let opened = recv(&mut a, &m, now).or_else(|_| recv(&mut b, &m, now)).unwrap();
        assert_eq!(opened, text);
    }
}

#[test]
fn device_rotates_prekeys_and_still_accepts_old_bundles() {
    let alice = device("alice@skylar");
    let mut bob = device("bob@skylar");
    let old_bundle = bob.bundle().to_vec();
    assert!(!bob.maintain(T0 + 3600, &mut OsRandom).unwrap());
    assert!(bob.maintain(T0 + PREKEY_ROTATION, &mut OsRandom).unwrap());
    assert_ne!(bob.bundle(), old_bundle.as_slice());

    // Alice still uses the old bundle she fetched earlier: Bob answers it.
    let mut dir = Directory { bundle: old_bundle, x25519: vec![], mlkem: vec![] };
    let now = T0 + PREKEY_ROTATION + 60;
    let (bundle, _, _) = dir.fetch();
    let view = verify_bundle(&bundle, b"bob@skylar", b"desktop-1", None, now).unwrap();
    let mut a = Session::initiate(&alice, &view.content, None, None, now, &mut OsRandom).unwrap();
    let out = a.encrypt(b"old bundle").unwrap();
    let alice_view = verify_bundle(alice.bundle(), b"alice@skylar", b"desktop-1", None, now).unwrap();
    let (_, pt) = bob.accept(&alice_view.content, &out.handshake.unwrap(), &out.message, now, &mut OsRandom).unwrap();
    assert_eq!(&*pt, b"old bundle");

    // Long after: expired keys are gone, the newest bundle still works.
    let later = T0 + SEALED_ROTATION * 3;
    assert!(bob.maintain(later, &mut OsRandom).unwrap());
    let bob = Device::decode(&bob.encode().unwrap()).unwrap();
    verify_bundle(bob.bundle(), b"bob@skylar", b"desktop-1", None, later + 1).unwrap();
}

#[test]
fn restored_responder_can_send() {
    let (alice, mut bob, mut dir) = setup();
    let (_, b) = connect(&alice, &mut bob, &mut dir, b"x");
    assert!(b.can_send(), "after receiving, Bob can send");
    let mut fresh = Session::decode(&b.encode().unwrap()).unwrap();
    assert!(fresh.encrypt(b"fine").is_ok());
}

#[test]
fn os_random_is_wired() {
    let mut a = [0u8; 32];
    let mut b = [0u8; 32];
    OsRandom.fill(&mut a).unwrap();
    OsRandom.fill(&mut b).unwrap();
    assert_ne!(a, b);
}
