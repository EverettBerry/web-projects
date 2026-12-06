import { checkCode, ExtractError, findRecipes } from '../_lib/extract.js';

// POST /api/recipes {items: ["Chicken thighs", ...]} -> Cooking Light recipes using them.
// The search can take over a minute, longer than Cloudflare waits for a first byte,
// so the response starts right away and sends a space every 15 seconds until the
// JSON is ready. Leading spaces don't affect JSON.parse.
export async function onRequestPost({ request, env }) {
  const denied = checkCode(request, env);
  if (denied) return denied;
  let body;
  try {
    body = await request.json();
  } catch {
    body = {};
  }
  const picks = (Array.isArray(body.items) ? body.items : []).map(s => String(s).trim().slice(0, 80)).filter(Boolean).slice(0, 20);
  const encoder = new TextEncoder();
  const stream = new ReadableStream({
    async start(controller) {
      const timer = setInterval(() => controller.enqueue(encoder.encode(' ')), 15000);
      let result;
      if (!picks.length) result = { error: 'Pick at least one sale item first.' };
      else {
        try {
          const { recipes, debug } = await findRecipes(env, picks);
          result = recipes.length ? { recipes, debug } : { error: "Couldn't find Cooking Light recipes for those items. Try picking a few different ones.", debug };
        } catch (err) {
          result = { error: err instanceof ExtractError ? err.message : 'Something went wrong. Try again.' };
        }
      }
      clearInterval(timer);
      controller.enqueue(encoder.encode(JSON.stringify(result)));
      controller.close();
    },
  });
  return new Response(stream, { headers: { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' } });
}
