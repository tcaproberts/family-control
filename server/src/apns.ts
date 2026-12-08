// Apple Push Notifications from a Worker: ES256 JWT (token-based auth) over HTTP/2 fetch.
import type { Env } from "./index";

export interface PushTarget { token: string; sandbox: boolean }
export interface PushMessage {
  title: string;
  body: string;
  data?: Record<string, unknown>;
  category?: string;          // notification actions, e.g. APPROVAL → Approve / Send back
  contentAvailable?: boolean; // wake the app briefly so it can refresh its locks
}

let cached: { jwt: string; at: number } | null = null;

function b64url(bytes: Uint8Array | string): string {
  const s = typeof bytes === "string" ? bytes : String.fromCharCode(...bytes);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

async function providerToken(env: Env): Promise<string | null> {
  if (!env.APNS_KEY_P8 || !env.APNS_KEY_ID || !env.APNS_TEAM_ID) return null;
  if (cached && Date.now() - cached.at < 40 * 60_000) return cached.jwt; // Apple allows 20–60 min
  const pem = env.APNS_KEY_P8.replace(/-----[^-]+-----/g, "").replace(/\s+/g, "");
  const der = Uint8Array.from(atob(pem), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const header = b64url(JSON.stringify({ alg: "ES256", kid: env.APNS_KEY_ID }));
  const claims = b64url(JSON.stringify({ iss: env.APNS_TEAM_ID, iat: Math.floor(Date.now() / 1000) }));
  const sig = new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(`${header}.${claims}`)));
  const jwt = `${header}.${claims}.${b64url(sig)}`;
  cached = { jwt, at: Date.now() };
  return jwt;
}

export async function sendPush(env: Env, targets: PushTarget[], msg: PushMessage): Promise<void> {
  if (!targets.length) return;
  const jwt = await providerToken(env);
  if (!jwt) return; // push not set up yet; apps refresh when opened
  const aps: Record<string, unknown> = { alert: { title: msg.title, body: msg.body }, sound: "default" };
  if (msg.category) aps.category = msg.category;
  if (msg.contentAvailable) aps["content-available"] = 1;
  const payload = JSON.stringify({ aps, ...(msg.data ?? {}) });
  await Promise.all(targets.map(async (t) => {
    const host = t.sandbox ? "api.sandbox.push.apple.com" : "api.push.apple.com";
    try {
      const res = await fetch(`https://${host}/3/device/${t.token}`, {
        method: "POST",
        headers: {
          authorization: `bearer ${jwt}`,
          "apns-topic": env.APNS_TOPIC,
          "apns-push-type": "alert",
          "apns-priority": "10",
        },
        body: payload,
      });
      if (!res.ok) console.warn("APNs", res.status, await res.text());
    } catch (e) {
      console.warn("APNs send failed", e);
    }
  }));
}
