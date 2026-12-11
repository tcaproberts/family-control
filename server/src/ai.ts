// Which AI checks chore photos: Claude when ANTHROPIC_API_KEY is set, otherwise Gemini.
import type { Env } from "./index";
import { reviewPhotoClaude } from "./claude";
import { reviewPhotoGemini, type PhotoVerdict } from "./gemini";

export type { PhotoVerdict };
export const aiKeySet = (env: Env): boolean => !!(env.ANTHROPIC_API_KEY || env.GEMINI_API_KEY);

export function reviewPhoto(env: Env, chore: string, jpeg: Uint8Array): Promise<PhotoVerdict> {
  return env.ANTHROPIC_API_KEY ? reviewPhotoClaude(env, chore, jpeg) : reviewPhotoGemini(env, chore, jpeg);
}
