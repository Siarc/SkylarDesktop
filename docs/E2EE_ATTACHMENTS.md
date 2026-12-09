# Skylar encrypted attachments

> Superseded: since 2026-12-09 the maintained copy is `docs/formats/E2EE_ATTACHMENTS.md` in the rust-core repository. Don't update this one.

**Status:** first version, 2026-12-08. Core: `rust/skylar_core/src/v2/attachment.rs`. Bridge: `rust/skylar_bridge/src/api/attachment.rs`. App: `lib/features/attachments/`, wired into `XmppChatRepository` (`lib/features/chats/data/xmpp_chat_attachments.dart`). Phone-signed-in (encrypted) chats only; the developer password sign-in refuses files.

A file is encrypted on the sender's device under its own random key, uploaded as ciphertext to the server's HTTP upload service (XEP-0363), and the link, key and digest travel inside the Skylar envelope ([E2EE_ENVELOPE.md](E2EE_ENVELOPE.md)) like any message.

## 1. File format (skylar-crypto FORMATS D15, F5-D6)

The format is skylar-crypto's v2 attachment format, unchanged. The core matches the spec's `files.txt` vectors byte for byte (0, 1, 65,536 and 65,537 bytes).

```
file      = AttachmentHeader ‖ chunk 0 ‖ … ‖ chunk (count − 1)
header    = blob(0x0C, 1: BE32(65536), 2: BE32(count), 3: BE64(size))     24 bytes
count     = max(1, ⌈size / 65536⌉)          (an empty file is one empty last chunk)
schedule  = HKDF-SHA256(salt = Z32, ikm = file key, info = "Skylar_Attachment_v2", 39)
            → chunk key [0:32], nonce prefix [32:39]
nonce(i)  = prefix ‖ BE32(i) ‖ (0x01 for the last chunk, else 0x00)
chunk i   = AES-256-GCM(chunk key, nonce(i), AD = "SkylarAttachment2" ‖ header, plaintext i) ‖ tag
```

- **File key:** 32 random bytes per file, never reused. It travels only inside the envelope.
- **Chunks:** 64 KiB of plaintext each (65,552 bytes encrypted), the last one shorter. Encrypted size = `24 + size + 16 × count`.
- **What fails:** a changed byte anywhere (the header is in every chunk's AD), a cut file (the last flag and the count), extra bytes, reordered chunks (the index in the nonce), a chunk from another file (another key), a re-headed file (the header in the AD), a wrong key. The decoder also refuses a header whose chunk size is not 65,536 or whose count doesn't match the size.
- **Digest:** the message carries the SHA-256 of the whole encrypted file. The receiver checks it before decrypting anything, so a file swapped or damaged on the server is reported as "doesn't match what was sent". (The chunks would refuse it anyway; the digest gives the clearer error and fails before any plaintext is written.)
- **Not padded:** the server sees the exact file size (the spec doesn't pad attachments).

Streaming: `encrypt_stream` / `decrypt_stream` (core, over `Read`/`Write`) hold one chunk in memory; the bridge goes file path to file path. Decryption writes `<output>.part` and renames it only after every chunk and the digest checked out; on failure the partial file is deleted. `Encryptor` / `Decryptor` encrypt and open single chunks (in any order) for callers that do their own I/O.

## 2. Envelope content `file`

```json
{"v":1,"type":"file","id":"8f3a…","ts":1765190400000,
 "url":"https://upload.example/…/9c1e….bin",
 "key":"<base64, 32 bytes>","digest":"<base64, SHA-256 of the encrypted file>",
 "size":3145851,"name":"report.pdf","mime":"application/pdf",
 "thumb":"<base64 PNG, ≤ 8 KiB, images only>","width":4032,"height":3024}
```

| Field | Meaning |
|---|---|
| `url` | Where to GET the encrypted file (the slot's GET URL). Must be `http` or `https` |
| `key` | The file key, 32 bytes |
| `digest` | SHA-256 of the encrypted file, 32 bytes |
| `size` | Plaintext size in bytes |
| `name` | The original file name (the receiver keeps only the last path component and replaces unsafe characters) |
| `mime`? | MIME type from the extension |
| `thumb`? | Images: a PNG preview, at most 40 px on the longer side and 8 KiB, so the envelope stays small. A larger one is dropped on receipt |
| `width`?, `height`? | Image dimensions in pixels |

It is sent like a text message (`<store/>`, fallback body, outbox), gets a delivery receipt, and the receiver drops a second copy with the same `id`. Dart: `FileContent` in `lib/features/e2ee/domain/e2ee_content.dart`.

## 3. Sending

1. The upload service's limit (disco, `UploadService.maxFileSize`) is checked against the **encrypted** size; over it, the message fails with "Too large: the server accepts files up to …".
2. The file is encrypted by the Rust core into the app's cache (`<cache>/attachments/.outgoing/`, random name).
3. A slot is requested for a **random name** (`<32 hex>.bin`, `application/octet-stream`) and the encrypted size, so the server learns neither the name nor the type.
4. The ciphertext is PUT with the slot's headers, streamed from disk with progress; the user can cancel.
5. The `file` content goes into the envelope. The encrypted copy is deleted.

Failures (no service, too large, slot or PUT error, file unreadable, cancelled, the envelope not sent) mark the message failed with the reason; **Retry** starts again where it stopped (an uploaded file is not uploaded again).

## 4. Receiving

- Images up to 5 MB download on their own; other files show name, size and a download button.
- The download is streamed to the cache and refused past the announced encrypted size (a server can't fill the disk); fewer bytes fail too.
- The digest is checked, then the file decrypted into `<cache>/attachments/<message id>/<safe name>`; the ciphertext is deleted.
- Failures show on the file row (download failed, doesn't match, couldn't decrypt, cancelled) with **Retry**.
- Ready files: **Open** (the system's default app) and **Save as…** (native save dialog).

UI: the attach button opens the native file dialog (several files at once); files dropped on the conversation are sent. Packages (macOS, Windows, Linux, web): `file_selector`, `url_launcher`, `desktop_drop`. macOS needs the `com.apple.security.files.user-selected.read-write` entitlement (added).

## 5. What the server can see

The encrypted file, its exact size, the upload and download times and addresses, and a random file name. Not the content, name, type, preview or dimensions. Anyone with the URL can download the ciphertext; without the key (inside the envelope) it is useless.

## 6. Open items

- **Dev ejabberd:** `mod_http_upload` hands out URLs on `192.168.52.129:5280`, which clients can't reach, and checks the Host header, so uploads fail from the desktop. `put_url` (and `get_url`, which defaults to it) should be `http://192.168.60.52:5280/upload` (or the public name later). `integration_test/attachments_test.dart` works around it with a test-only HTTP client and prints a warning.
- **HTTPS:** the dev service is plain HTTP. The content is encrypted and authenticated either way, but production should use HTTPS (metadata, and to avoid tampering that only shows up as a failed download).
- **Storage:** decrypted files stay in the app's cache until it is cleared; there is no per-chat cleanup or encrypted local storage yet (phase 4). Chats themselves are not persisted yet, so attachments disappear from the UI on restart.
- **Expiry:** files stay on the upload service until ejabberd's own cleanup; nothing deletes them after delivery.
- **No resume:** an interrupted upload or download starts again from the beginning.
- **Captions, videos (preview frames), voice notes, galleries:** later.
- **Size leak:** sizes are not padded; padding would need a format change agreed with the other platforms.
