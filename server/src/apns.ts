// Apple Push Notifications from a Worker: ES256 JWT (token-based auth) over HTTP/2 fetch.
import type { Env } from "./index";

export interface PushTarget { token: string; sandbox: boolean; id?: string } // id = the device row, for the health check
export interface PushMessage {
  title: string;
  body: string;
  data?: Record<string, unknown>;
  category?: string;          // notification actions, e.g. APPROVAL → Approve / Send back
  contentAvailable?: boolean; // wake the app briefly so it can refresh its locks
  mutableContent?: boolean;   // run the app's Notification Service Extension on the alert push
}

/** Apple's limit for one notification payload. */
export const APNS_MAX_BYTES = 4096;

/** The alert payload exactly as sendPush builds it, to check its size before sending. */
export function alertPayload(msg: PushMessage): string {
  const aps: Record<string, unknown> = { alert: { title: msg.title, body: msg.body }, sound: "default" };
  if (msg.category) aps.category = msg.category;
  if (msg.contentAvailable) aps["content-available"] = 1;
  if (msg.mutableContent) aps["mutable-content"] = 1;
  return JSON.stringify({ aps, ...(msg.data ?? {}) });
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

/** Apple's answer for one device: ok, or the status and reason (e.g. "410 Unregistered"). */
export interface PushResult { target: PushTarget; ok: boolean; error?: string }

export async function sendPush(env: Env, targets: PushTarget[], msg: PushMessage,
  onResults?: (results: PushResult[]) => Promise<void>): Promise<void> {
  if (!targets.length) return;
  const jwt = await providerToken(env);
  if (!jwt) return; // push not set up yet; apps refresh when opened
  // A kid's phone must refresh even when its notifications are turned off. An alert push can't wake
  // the app then, so a silent background push goes along with it (Apple requires priority 5 for those).
  const silentPayload = JSON.stringify({ aps: { "content-available": 1 }, ...(msg.data ?? {}) });
  const sends: { payload: string; type: "alert" | "background"; priority: string }[] = [
    { payload: alertPayload(msg), type: "alert", priority: "10" },
  ];
  if (msg.contentAvailable) sends.push({ payload: silentPayload, type: "background", priority: "5" });
  const results: PushResult[] = [];
  await Promise.all(targets.flatMap((t) => sends.map(async (s) => {
    const host = t.sandbox ? "api.sandbox.push.apple.com" : "api.push.apple.com";
    try {
      const res = await fetch(`https://${host}/3/device/${t.token}`, {
        method: "POST",
        headers: {
          authorization: `bearer ${jwt}`,
          "apns-topic": env.APNS_TOPIC,
          "apns-push-type": s.type,
          "apns-priority": s.priority,
        },
        body: s.payload,
      });
      if (res.ok) {
        if (s.type === "alert") results.push({ target: t, ok: true });
      } else {
        const text = await res.text();
        console.warn("APNs", s.type, res.status, text);
        let reason = "";
        try { reason = String((JSON.parse(text) as { reason?: string }).reason ?? ""); } catch { /* not JSON */ }
        results.push({ target: t, ok: false, error: `${res.status}${reason ? ` ${reason}` : ""}` });
      }
    } catch (e) {
      console.warn("APNs send failed", e); // a network blip, not a verdict on the device
    }
  })));
  if (onResults) {
    try { await onResults(results); } catch (e) { console.warn("recording push results failed", e); }
  }
}
