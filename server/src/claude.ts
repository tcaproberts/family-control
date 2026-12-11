// AI photo review with Claude (Anthropic SDK). One photo, one chore → done / not_done / unsure.
import Anthropic from "@anthropic-ai/sdk";
import type { Env } from "./index";
import { PROMPT, toBase64, type PhotoVerdict } from "./gemini";

const SCHEMA = {
  type: "object",
  properties: {
    verdict: { type: "string", enum: ["done", "not_done", "unsure"] },
    reason: { type: "string" },
  },
  required: ["verdict", "reason"],
  additionalProperties: false,
};

const failed = (error: string): PhotoVerdict => ({ verdict: "unsure", reason: "The AI check didn't work this time.", error });

export async function reviewPhotoClaude(env: Env, chore: string, jpeg: Uint8Array): Promise<PhotoVerdict> {
  const client = new Anthropic({ apiKey: env.ANTHROPIC_API_KEY!, maxRetries: 2, timeout: 60_000 });
  try {
    const msg = await client.messages.create({
      model: env.CLAUDE_MODEL || "claude-haiku-5-5",
      max_tokens: 4000,
      output_config: { effort: "low", format: { type: "json_schema", schema: SCHEMA } },
      messages: [{
        role: "user",
        content: [
          { type: "image", source: { type: "base64", media_type: "image/jpeg", data: toBase64(jpeg) } },
          { type: "text", text: PROMPT(chore) },
        ],
      }],
    });
    if (msg.stop_reason !== "end_turn") return failed(`Claude stopped: ${msg.stop_reason}`);
    const text = msg.content.map((b) => (b.type === "text" ? b.text : "")).join("");
    const parsed = JSON.parse(text) as Partial<PhotoVerdict>;
    const verdict = parsed.verdict === "done" || parsed.verdict === "not_done" ? parsed.verdict : "unsure";
    return { verdict, reason: String(parsed.reason ?? "").slice(0, 200) || "No reason given." };
  } catch (e) {
    if (e instanceof Anthropic.APIError) {
      console.warn("Claude", e.status, e.message.slice(0, 500));
      return failed(`Claude answered ${e.status ?? "no status"}`);
    }
    if (e instanceof SyntaxError) return failed("no usable answer from Claude");
    console.warn("Claude review failed", e);
    return failed("Claude could not be reached");
  }
}
