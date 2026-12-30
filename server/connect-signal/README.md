# Looper Connect signaling server

Lets two Looper Music phones find each other over the internet so they can open
a direct, encrypted WebRTC link. Music, lyrics, artwork and shared files then go
phone to phone; this server only passes the short, signed setup messages.

## Deploy (Cloudflare, free plan is enough)

```sh
cd server/connect-signal
npx wrangler login
npx wrangler deploy
```

Wrangler prints the URL, e.g. `https://looper-connect-signal.<you>.workers.dev`.
Build the app with it:

```sh
flutter build apk --dart-define=LOOPER_SIGNAL_URL=wss://looper-connect-signal.<you>.workers.dev/ws
```

(Users can also paste a server address under Settings > Looper Connect >
Over the internet.)

## TURN (recommended)

Some mobile and office networks block direct links. A TURN server relays the
(encrypted) traffic for those. Create a TURN key in the Cloudflare dashboard
(Realtime > TURN Server) and set:

```sh
npx wrangler secret put TURN_KEY_ID
npx wrangler secret put TURN_KEY_API_TOKEN
```

A self-hosted coturn works too: set `TURN_URLS`, `TURN_USERNAME`, `TURN_CREDENTIAL`.

## Check it

```sh
curl https://looper-connect-signal.<you>.workers.dev/health   # -> ok
```

## Security

- A device's address is its Ed25519 public key; it must sign a fresh challenge
  to receive messages for it.
- Every forwarded message is also signed by the sending device and checked by
  the receiver against the key it paired with, so the server cannot forge or
  alter offers (which carry the DTLS fingerprints of the WebRTC link).
- Internet pairing uses a one-time invite secret that never passes through the
  server (only an HMAC made with it does).
