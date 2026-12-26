// Looper Connect signaling server (Cloudflare Worker + Durable Objects).
//
// It only introduces two Looper Music devices to each other so they can open
// a direct WebRTC connection. It never sees music, and it cannot read or forge
// what the devices tell each other: every message is signed end to end with
// the sender's Ed25519 device key, and the WebRTC link itself is encrypted
// (DTLS) with fingerprints inside those signed messages.
//
// A device's address is its Ed25519 public key (base64url, no padding). Each
// address gets its own Durable Object, which holds that device's socket.
//
// Client protocol (JSON text frames over wss://<host>/ws?addr=<address>):
//   server -> {type:"challenge", nonce}
//   client -> {type:"hello", sig}            sig = Ed25519("looper-signal-v1|" + nonce + "|" + addr)
//   server -> {type:"ready"}
//   client -> {type:"send", id, to, data}    -> {type:"sent", id} | {type:"offline", id, to}
//   client -> {type:"online", id, addrs:[]}  -> {type:"online", id, addrs:[...online]}
//   client -> {type:"ice", id}               -> {type:"ice", id, iceServers:[...]}
//   client -> {type:"ping"}                  -> {type:"pong"}
//   server -> {type:"msg", from, data}       (a message another device sent here)

const MAX_FRAME = 64 * 1024;
const RATE_WINDOW_MS = 10_000;
const RATE_MAX = 120;
const MAX_ONLINE_QUERY = 64;
const ADDR_RE = /^[A-Za-z0-9_-]{43}$/;

const INVITE_PAGE = `<!DOCTYPE html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Looper Connect invite</title>
<style>
body{margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;background:#0a0a0a;color:#fff;font-family:system-ui,sans-serif;text-align:center}
main{max-width:340px;padding:24px}h1{font-size:22px;margin:0 0 8px}p{color:#aaa;line-height:1.5}
a{display:inline-block;margin-top:16px;padding:14px 28px;border-radius:999px;background:#c0e200;color:#000;font-weight:600;text-decoration:none}
</style></head><body><main>
<h1>Looper Connect</h1>
<p id="who">You were invited to listen together.</p>
<a id="open" href="#">Open in Looper Music</a>
<p style="font-size:13px">Needs Looper Music on this phone.</p>
</main><script>
var q=location.hash.slice(1);var link='looper://connect/invite?'+q;
try{var n=new URLSearchParams(q).get('n');if(n)document.getElementById('who').textContent=n+' invited you to listen together.';}catch(e){}
document.getElementById('open').href=link;if(q)location.replace(link);
</script></body></html>`;

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (url.pathname === "/health") {
      return new Response("ok", { headers: { "content-type": "text/plain" } });
    }
    if (url.pathname === "/i") {
      // Invite landing page. The invite (and its one-time secret) is in the
      // #fragment, which browsers never send to this server.
      return new Response(INVITE_PAGE, {
        headers: {
          "content-type": "text/html; charset=utf-8",
          "cache-control": "public, max-age=3600",
          "referrer-policy": "no-referrer",
        },
      });
    }
    if (url.pathname !== "/ws") return new Response("Not found", { status: 404 });
    if (request.headers.get("Upgrade") !== "websocket") {
      return new Response("WebSocket upgrade required", { status: 426 });
    }
    const addr = url.searchParams.get("addr") || "";
    if (!ADDR_RE.test(addr)) return new Response("Bad address", { status: 400 });
    return env.DEVICE.get(env.DEVICE.idFromName(addr)).fetch(request);
  },
};

export class Device {
  constructor(state, env) {
    this.state = state;
    this.env = env;
  }

  async fetch(request) {
    const url = new URL(request.url);
    // Internal calls from other Device objects.
    if (url.pathname === "/deliver") {
      const sockets = this.readySockets();
      if (sockets.length === 0) return new Response("offline", { status: 404 });
      const body = await request.text();
      for (const ws of sockets) {
        try {
          ws.send(body);
        } catch (_) {}
      }
      return new Response("ok");
    }
    if (url.pathname === "/online") {
      return new Response(this.readySockets().length > 0 ? "1" : "0");
    }

    const addr = url.searchParams.get("addr") || "";
    const pair = new WebSocketPair();
    const [client, server] = Object.values(pair);
    this.state.acceptWebSocket(server);
    const nonce = randomToken();
    server.serializeAttachment({ addr, nonce, ready: false, windowStart: Date.now(), count: 0 });
    server.send(JSON.stringify({ type: "challenge", nonce }));
    return new Response(null, { status: 101, webSocket: client });
  }

  readySockets() {
    return this.state.getWebSockets().filter((ws) => {
      const a = ws.deserializeAttachment();
      return a && a.ready;
    });
  }

  async webSocketMessage(ws, raw) {
    if (typeof raw !== "string" || raw.length > MAX_FRAME) {
      ws.close(1009, "Frame too large");
      return;
    }
    const att = ws.deserializeAttachment() || {};
    const now = Date.now();
    if (now - att.windowStart > RATE_WINDOW_MS) {
      att.windowStart = now;
      att.count = 0;
    }
    att.count += 1;
    if (att.count > RATE_MAX) {
      ws.serializeAttachment(att);
      ws.close(1008, "Slow down");
      return;
    }

    let msg;
    try {
      msg = JSON.parse(raw);
    } catch (_) {
      ws.close(1007, "Invalid JSON");
      return;
    }

    if (!att.ready) {
      if (msg.type !== "hello" || typeof msg.sig !== "string") {
        ws.close(1008, "Hello required");
        return;
      }
      const ok = await verifyEd25519(att.addr, `looper-signal-v1|${att.nonce}|${att.addr}`, msg.sig);
      if (!ok) {
        ws.close(1008, "Bad signature");
        return;
      }
      // One live socket per device: an app restart replaces the old one.
      for (const other of this.readySockets()) {
        try {
          other.close(4000, "Replaced");
        } catch (_) {}
      }
      att.ready = true;
      ws.serializeAttachment(att);
      ws.send(JSON.stringify({ type: "ready" }));
      return;
    }
    ws.serializeAttachment(att);

    switch (msg.type) {
      case "ping":
        ws.send(JSON.stringify({ type: "pong" }));
        return;
      case "send": {
        if (!ADDR_RE.test(msg.to || "") || msg.data == null) return;
        const body = JSON.stringify({ type: "msg", from: att.addr, data: msg.data });
        const stub = this.env.DEVICE.get(this.env.DEVICE.idFromName(msg.to));
        const res = await stub.fetch("https://device/deliver", { method: "POST", body });
        ws.send(
          JSON.stringify(
            res.ok ? { type: "sent", id: msg.id } : { type: "offline", id: msg.id, to: msg.to },
          ),
        );
        return;
      }
      case "online": {
        const addrs = Array.isArray(msg.addrs)
          ? msg.addrs.filter((a) => typeof a === "string" && ADDR_RE.test(a)).slice(0, MAX_ONLINE_QUERY)
          : [];
        const results = await Promise.all(
          addrs.map(async (a) => {
            const stub = this.env.DEVICE.get(this.env.DEVICE.idFromName(a));
            const res = await stub.fetch("https://device/online");
            return (await res.text()) === "1" ? a : null;
          }),
        );
        ws.send(JSON.stringify({ type: "online", id: msg.id, addrs: results.filter(Boolean) }));
        return;
      }
      case "ice":
        ws.send(JSON.stringify({ type: "ice", id: msg.id, iceServers: await iceServers(this.env) }));
        return;
      default:
        return;
    }
  }

  async webSocketClose(ws, code) {
    try {
      ws.close(code, "closed");
    } catch (_) {}
  }

  async webSocketError(ws) {
    try {
      ws.close(1011, "error");
    } catch (_) {}
  }
}

/// STUN always; TURN from Cloudflare Realtime (TURN_KEY_ID + TURN_KEY_API_TOKEN)
/// and/or a self-hosted coturn (TURN_URLS + TURN_USERNAME + TURN_CREDENTIAL).
async function iceServers(env) {
  const servers = [{ urls: ["stun:stun.cloudflare.com:3478", "stun:stun.l.google.com:19302"] }];
  if (env.TURN_KEY_ID && env.TURN_KEY_API_TOKEN) {
    try {
      const res = await fetch(
        `https://rtc.live.cloudflare.com/v1/turn/keys/${env.TURN_KEY_ID}/credentials/generate-ice-servers`,
        {
          method: "POST",
          headers: {
            Authorization: `Bearer ${env.TURN_KEY_API_TOKEN}`,
            "Content-Type": "application/json",
          },
          body: JSON.stringify({ ttl: 86400 }),
        },
      );
      if (res.ok) {
        const json = await res.json();
        const list = Array.isArray(json.iceServers) ? json.iceServers : [json.iceServers];
        for (const s of list) if (s && s.urls) servers.push(s);
      }
    } catch (_) {}
  }
  if (env.TURN_URLS && env.TURN_USERNAME && env.TURN_CREDENTIAL) {
    servers.push({
      urls: env.TURN_URLS.split(",").map((u) => u.trim()).filter(Boolean),
      username: env.TURN_USERNAME,
      credential: env.TURN_CREDENTIAL,
    });
  }
  return servers;
}

async function verifyEd25519(addr, message, sigB64) {
  try {
    const key = await crypto.subtle.importKey("raw", b64urlDecode(addr), { name: "Ed25519" }, false, ["verify"]);
    return await crypto.subtle.verify({ name: "Ed25519" }, key, b64Decode(sigB64), new TextEncoder().encode(message));
  } catch (_) {
    return false;
  }
}

function randomToken() {
  const bytes = new Uint8Array(24);
  crypto.getRandomValues(bytes);
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function b64urlDecode(s) {
  return b64Decode(s.replace(/-/g, "+").replace(/_/g, "/"));
}

function b64Decode(s) {
  const padded = s + "=".repeat((4 - (s.length % 4)) % 4);
  const bin = atob(padded);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}
