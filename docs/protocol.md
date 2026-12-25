# The optimg protocol

How the optimg phone app and the PC program talk to each other, for people who write another PC program or phone app.

The phone trusts the PC's answers and deletes originals. A deleted original exists only on the PC. So one rule matters most:
**if it isn't certain, it isn't there.**

## 1. Answers that allow deleting an original

One photo can consist of several files (the video of a Live Photo, an edited version and so on). The phone may delete the
original of a photo only if **every file of that photo** passes both of these:

1. `/verify` answers with status code 200, and the value for the file's hash is JSON `true`.
2. Right before the deletion, `/check` answers with status code 200, and the value for the file's hash is the string
   `"stored"`.

Everything else means "not on the PC":

- The hash isn't in the answer.
- The value is `false`, `"missing"` or `"optimizedCopy"`, an unknown string, or a value of another type (`"true"`, `1`).
- The status code isn't 200. The body isn't a JSON object.
- The connection failed or was cut. There was no answer in time. The certificate's fingerprint is different.

The 204 of `/files` only says that the file was saved. That alone isn't enough to delete anything. A photo without any file to
confirm is not a confirmed photo.

What was confirmed is the content that was read to calculate the hash. If a photo has changed at all since its files were read
then, it isn't deleted, even if it changed before `/verify`. Right before the deletion, the phone checks again that the photo
hasn't changed.

## 2. Finding the PC

The PC announces itself with Bonjour (mDNS).

- Service type: `_optimg._tcp`
- TXT entry: `pcId`, the same value as the one given when connecting.
- Port: the one the PC is listening on now. There is no fixed number.

The PC's address can change. The phone doesn't store it, and looks for the service with the same `pcId` each time. The phone app
connects over IPv4 only. If there are several addresses with the same `pcId`, it asks each of them and uses one where the
certificate's fingerprint and the token are right.

## 3. Checking the PC

All communication is HTTPS (HTTP/1.1). The PC uses a certificate it signed itself.

- The phone compares the SHA-256 of the certificate it receives (DER) with `certSha256` from the QR code. If they differ, it
  closes the connection without sending anything.
- It doesn't look at the issuer, the name or the address. It doesn't trust a certificate signed by a public authority either if
  the fingerprint is different.
- It uses no proxy and follows no redirects.

The PC's certificate and private key must stay the same. If they change, every phone has to be connected again. The fingerprint
is 64 lowercase hexadecimal digits.

## 4. QR code

The PC shows this text as a QR code:

```
optimg://pair?pcId=...&host=...&port=...&certSha256=...&code=...
```

| Item | Meaning |
| --- | --- |
| `pcId` | Text that identifies the PC. It never changes |
| `host` | IPv4 address of the PC for the phone to connect to |
| `port` | Port, from 1 to 65535 |
| `certSha256` | SHA-256 of the certificate, 64 lowercase hexadecimal digits |
| `code` | Pairing code that works only once |

Values are converted to UTF-8 and URL-encoded. A space is `+` or `%20`, and the character `+` is `%2B`. No value is empty.

`code` must be random text that is too long to guess. When a new QR code is shown, the earlier code is no longer valid.

## 5. Requests

There are five requests. Every hash is the SHA-256 of a file's content, as 64 lowercase hexadecimal digits.

| Request | Token | Success |
| --- | --- | --- |
| `POST /pair` | none | 200 |
| `POST /check` | required | 200 |
| `PUT /files/<hash>` | required | 204 |
| `POST /verify` | required | 200 |
| `POST /copies` | required | 204 |

- The token goes in the header `authorization: Bearer <token>`.
- The phone gives the length of the body in `content-length`.
- The first line and the headers of a request may have 64 KB (65,536 bytes) in total. If they are larger, the PC answers 400
  and closes the connection. With 100 header lines or more, it may answer 431 instead.
- The body of a `POST` is a JSON object in UTF-8 of up to 1 MB (1,048,576 bytes).
- A list of hashes has at most 500 entries. The PC answers 400 to a longer one, so the phone sends it in parts.
- The PC keeps files and records separately for each phone. It answers as if those of other phones didn't exist.

### `/pair`

```json
{"code": "code from the QR code", "phoneId": "text that identifies the phone", "phoneName": "name of the phone's folder"}
```

```json
{"pcId": "...", "pcName": "name of the PC", "certSha256": "...", "token": "token of this phone"}
```

- The phone stores `pcId` and `certSha256` from this answer and uses them for every later connection. It doesn't use the values
  from the QR code for that, so both must be the same as in the QR code.
- `phoneId` isn't empty, and stays the same when the same phone connects again.
- If the code is wrong or was already used, the answer is 403. A right code can't be used again, even if something fails
  afterwards.
- When the same `phoneId` connects again, its earlier token is no longer valid, and the saved files still belong to that phone.

### `/check`

```json
{"hashes": ["<hash>", "<hash>"]}
```

```json
{"<hash>": "stored", "<hash>": "missing"}
```

| Value | Meaning |
| --- | --- |
| `stored` | The file was received from this phone and saved, and is there with the right size. Its content isn't read again |
| `optimizedCopy` | A smaller copy registered with `/copies`. The phone doesn't send it again. Takes precedence over `stored` |
| `missing` | Everything else |

### `/files/<hash>`

The body is the content of the file, unchanged. The header `x-optimg-info` contains this JSON, converted to UTF-8 and then to
base64url:

```json
{"sha256": "<hash>", "name": "IMG_0001.HEIC", "size": 1234567, "takenAt": "2026-12-23T10:20:30.123456"}
```

- `size` is an integer of 0 or more.
- `takenAt` is when the photo was taken, in the phone's local time. It has no time zone such as `Z` or `+09:00`. The fraction of
  the second is optional and has up to 6 digits.
- If `sha256` differs from the hash in the address, the answer is 400. If `content-length` differs from `size`, or the size or
  hash of the received content is different, the answer is 422. After a 422, the phone app sends the file once more.

The PC answers 204 only after a file with the right size and hash is completely written to the disk. If the hash is already
saved, it may answer 204 without saving it again.

The PC decides on the file's name and place. But it never overwrites a saved file, and whatever `name` contains, it never writes
outside the storage folder.

### `/verify`

The body is the same as for `/check`.

```json
{"<hash>": true, "<hash>": false}
```

`true` means that the PC has **now read the file on the disk again from beginning to end** and its SHA-256 is that hash. If there
is no record, the file is gone, its content is different or it couldn't be read, the value is `false`. Whether the hash is
registered as a smaller copy doesn't matter.

If the file is gone or its content is different, the PC deletes its record. Then `/check` answers `missing` and the phone sends
the file again. If the file just couldn't be read, the record stays.

### `/copies`

The body is the same as for `/check`. It registers the hashes of the smaller copies the phone made. The phone registers them
before it adds the copies to its library, so that they aren't backed up as originals. The PC registers the whole list or nothing.

## 6. Status codes

The body of an answer that isn't a success has no meaning.

| Code | Meaning |
| --- | --- |
| 400 | The body or a header has the wrong form |
| 401 | There is no token, or the PC doesn't know it |
| 403 | The pairing code is wrong or was already used |
| 404 | There is no such address |
| 405 | This address doesn't take this method (`GET` and so on) |
| 413 | The JSON body is larger than 1 MB |
| 422 | The received content differs from the given size or hash |
| 431 | There are too many header lines. Fewer than 100 are always accepted |
| 500 | An unexpected error occurred on the PC. The answer doesn't contain its details, such as file paths |
| 503 | The storage folder is missing, for example because an external disk is unplugged. The PC doesn't create a new one |
| 507 | The disk is full |

The PC reads the body to its end before it answers, even when it reports a failure. If it answered with part of the body unread,
the connection could be cut before the phone gets the status code.

If the storage folder disappears during a request, the PC doesn't answer with success.

## 7. Waiting times

The PC closes the connection if the next piece of a body doesn't arrive for **1 minute**, because nothing tells it that a phone
has left the Wi-Fi. The time for saving and checking doesn't count. A file that wasn't received completely isn't saved.

For a request without a valid token, the PC waits 1 minute in total for the whole body. For `/pair` with a body of up to 1 MB, it
is 1 minute for each piece. The PC accepts up to 32 connections from one address and 128 in total, and closes any others at once.

The present phone app gives up if there is no answer within these times, so the PC must answer sooner:

| What | Time |
| --- | --- |
| Connecting, sending one piece, waiting for an answer | 30 seconds each |
| Answer to `/files` | 30 seconds plus 1 second for every 10 MB of the file |
| Answer to `/verify` | 10 minutes |
