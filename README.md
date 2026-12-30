# Squawk

A dummy identity provider for testing applications, not for protecting them. It signs you
in as anybody you like with one click, fills an application with users and groups over
SCIM, and sends it security signals over SSF. Use it to try the paths that are awkward
to reach with a real provider: a person in no groups, an account that is disabled
halfway through a session, a token with the wrong audience.

> [!WARNING]
> There are no passwords, and the console has no sign-in. Whoever can open it can sign
> in to every connected application as anyone. Keep it on loopback or a private network,
> and connect it to things you can afford to lose.

## Run it

```bash
swift run squawk           # Swift 6.2 or later, macOS or Linux
docker compose up --build  # or in a container
```

Open <http://localhost:9400>. It starts with six people and four groups.

| Variable | Default | |
| --- | --- | --- |
| `SQUAWK_URL` | `http://localhost:9400` | The address applications and browsers use. It is also the issuer, so changing it later breaks existing connections. |
| `SQUAWK_HOST` | `127.0.0.1` | Address to listen on |
| `SQUAWK_PORT` | `9400` | Port to listen on |
| `SQUAWK_DATA` | `data/squawk.json` | Where people, groups, applications and signing keys are kept |
| `SQUAWK_TLS_CERT`, `SQUAWK_TLS_KEY` | | PEM files, if it should speak HTTPS itself |

## Connect an application

Add it on the Applications page. The three parts are independent, so fill in only what
you want to test.

**Sign-in (OIDC).** Give the application the discovery address,
`<url>/.well-known/openid-configuration`, and the client ID and secret from the page. An
application that isn't on the list may sign in too, with any client ID and secret.

- Authorization code flow, with or without PKCE, plus refresh tokens, client credentials,
  UserInfo and logout. ID tokens are signed with RS256.
- The sign-in page lists everybody. Under its options you can change the groups or break
  the token for that one sign-in: bad signature, unknown key, wrong issuer, wrong
  audience, wrong nonce or expired.
- For unattended tests, pick an automatic user in the settings and the page is skipped.

**Provisioning (SCIM 2.0).** Enter the application's SCIM address and token, then sync by
hand or on every change. Only the differences are sent, as PATCH or PUT. An account that
is already there under the same name is taken over, as real providers do. A user's
`externalId` is the same as the `sub` in their tokens. For anything a sync wouldn't send,
write the request yourself.

**Signals (SSF 1.0).** Give the application `<url>` as the transmitter and the token from
the page, and let it create its stream. Push and poll both work. Then pick an event from
CAEP or RISC, a subject and a person, and send it. Signals can carry the same faults as
ID tokens, and can be sent again unchanged to check that an application applies them once.

The Activity page shows every request in both directions with its body.

## Use it from a script

The console uses a JSON API that you can call as well.

```bash
idp=http://localhost:9400/api

# Create somebody, in a group
curl $idp/users -H 'Content-Type: application/json' \
  -d '{"username": "grace", "email": "grace@example.com", "groupIDs": ["00000000-0000-4000-9000-000000000002"]}'

# Disable an account
curl -X PUT $idp/users/00000000-0000-4000-8000-000000000002 \
  -H 'Content-Type: application/json' -d '{"active": false}'

# End somebody's sessions
curl $idp/signals -H 'Content-Type: application/json' -d '{
  "type": "https://schemas.openid.net/secevent/caep/event-type/session-revoked",
  "subject": {"format": "email", "email": "alice@example.com"}}'

# Back to the first six people
curl -X POST $idp/reset
```

| Request | |
| --- | --- |
| `GET /state` | Everything, except SCIM tokens |
| `POST /users`, `PUT` and `DELETE /users/:id` | Fields you leave out keep their value |
| `POST /users/random` | `{"count": 50, "groupIDs": []}` |
| `POST /groups`, `PUT` and `DELETE /groups/:id` | `{"name": "", "memberIDs": []}` |
| `POST /applications`, `PUT` and `DELETE /applications/:id` | |
| `POST /applications/:id/sync` | Sync now, and report what went wrong |
| `POST /applications/:id/forget` | Forget what was sent, so the next sync starts over |
| `POST /applications/:id/scim` | `{"method": "", "path": "", "body": {}}` |
| `POST /signals` | Also takes `payload`, `streamIDs`, `fault` and `force` |
| `POST /signals/resend` | `{"activityID": 0}` |
| `PUT` and `DELETE /streams/:id` | `{"status": "paused", "reason": ""}` |
| `PUT /settings` | `{"automaticUserID": ""}` |
| `POST /keys/rotate`, `POST /reset` | |
| `GET` and `DELETE /activity` | `?after=` an entry's ID |

## Develop

```bash
swift test
swift format lint --strict --recursive Package.swift Sources Tests
```

The tests run the server against [swift-scim](https://github.com/samcat116/swift-scim) and
[swift-ssf](https://github.com/samcat116/swift-ssf). The server itself has its own code
for both on purpose, so that one misreading of a spec can't hide behind the same one on
the other side.
