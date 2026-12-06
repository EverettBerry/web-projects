import Anthropic from '@anthropic-ai/sdk';
import { betaZodOutputFormat } from '@anthropic-ai/sdk/helpers/beta/zod';
import { z } from 'zod';

export const AISLES = ['Produce', 'Meat & Seafood', 'Dairy & Eggs', 'Bakery', 'Pantry', 'Frozen', 'Snacks & Drinks', 'Household & Other'];

const Result = z.object({
  items: z.array(z.object({
    id: z.number().nullable(),
    name: z.string(),
    deal: z.string(),
    aisle: z.enum(AISLES),
  })),
});

export class ExtractError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

const RULES = `For each item give:
- id: the line's id when reading a list, otherwise null
- name: a short, plain name a shopper would say, keeping the brand only when it matters (e.g. "Boneless chicken breast", "Bowl & Basket pasta", "Hass avocados")
- deal: the price as printed, including any unit or multi-buy (e.g. "$1.99/lb", "2 for $5", "$0.88 with eCoupon")
- aisle: one of ${AISLES.join(', ')}. Use "Household & Other" for anything that isn't food or drink.`;

export const IMAGE_PROMPT = store => `The ${store || 'grocery store'} weekly sale ad is attached as screenshots, pasted text, or both. List every item on sale.\n\n${RULES}`;

export const LIST_PROMPT = (store, lines) => `This is a list of items from the ${store} weekly sale ad, one per line as "id | name | price | price notes". Return one item for every line.\n\n${RULES}\n\nAd items:\n${lines}`;

function client(env) {
  if (!env.ANTHROPIC_API_KEY) throw new ExtractError(500, 'The site is missing its Anthropic API key.');
  return new Anthropic({ apiKey: env.ANTHROPIC_API_KEY });
}

function apiError(err) {
  if (err instanceof Anthropic.RateLimitError) return new ExtractError(429, 'Too many requests right now. Try again in a few minutes.');
  if (err instanceof Anthropic.AuthenticationError) return new ExtractError(500, "The site's Anthropic API key isn't valid.");
  if (err instanceof Anthropic.BadRequestError) return new ExtractError(400, "Claude couldn't read that. Try fewer or smaller screenshots.");
  if (err instanceof Anthropic.APIError) return new ExtractError(502, "Couldn't reach Claude. Try again in a minute.");
  return err;
}

// Sends the ad (images or a text list) to Claude and returns cleaned items.
export async function extractItems(env, content, effort) {
  const claude = client(env);
  let msg;
  try {
    msg = await claude.beta.messages.parse({
      model: 'claude-opus-5-5',
      max_tokens: 16000,
      betas: ['server-side-fallback-2026-07-01'],
      fallbacks: 'default',
      output_config: { effort, format: betaZodOutputFormat(Result) },
      messages: [{ role: 'user', content }],
    });
  } catch (err) {
    throw apiError(err);
  }
  if (msg.stop_reason === 'refusal') throw new ExtractError(422, "Claude couldn't read that ad. Try different screenshots.");
  if (msg.stop_reason === 'max_tokens') throw new ExtractError(413, 'That ad was too long to read at once. Try fewer screenshots.');
  const items = msg.parsed_output ? msg.parsed_output.items : [];
  return items.map(x => ({
    id: x.id,
    name: x.name.slice(0, 80),
    deal: x.deal.slice(0, 40),
    aisle: x.aisle,
  })).filter(x => x.name);
}

const RECIPE_SITE = 'cookinglight.com';

const recipePrompt = picks => `Find Cooking Light dinner recipes for a family of four that use these grocery items, which are on sale this week:
${picks.map(p => `- ${p}`).join('\n')}

Search cookinglight.com for each item, and open Cooking Light roundup pages (like "best chicken recipes") when they list better matches. Pick 5 dinner main dishes, each a single recipe page (a URL under cookinglight.com/recipes/). Each recipe should feature at least one of the items above; recipes that use several are better, and together they should cover as many of the items as you can. Vary the main dish, and skip desserts, drinks and side dishes.

Reply with only a JSON array, no other text:
[{"title": "...", "url": "https://www.cookinglight.com/recipes/...", "uses": ["items from the list above that the recipe uses, worded exactly as listed"], "alsoNeed": ["other main ingredients to buy, short, max 8, skip salt, pepper, oil and water"], "minutes": total time as a number or null}]
Use only URLs that appeared in your search results.`;

function parseJsonArray(text) {
  const start = text.indexOf('['), end = text.lastIndexOf(']');
  if (start < 0 || end < start) return [];
  try {
    const v = JSON.parse(text.slice(start, end + 1));
    return Array.isArray(v) ? v : [];
  } catch {
    return [];
  }
}

// Searches Cooking Light for recipes that use the picked sale items. Only URLs
// that came back from the search or a fetched Cooking Light page are kept.
export async function findRecipes(env, picks) {
  const claude = client(env);
  const tools = [
    { type: 'web_search_20260318', name: 'web_search', max_uses: 8, allowed_domains: [RECIPE_SITE] },
    { type: 'web_fetch_20260318', name: 'web_fetch', max_uses: 4, allowed_domains: [RECIPE_SITE] },
  ];
  const messages = [{ role: 'user', content: recipePrompt(picks) }];
  const seen = new Set();
  let msg, container;
  try {
    for (let round = 0; round < 4; round++) {
      msg = await claude.beta.messages.create({
        model: 'claude-opus-5-5',
        max_tokens: 16000,
        betas: ['server-side-fallback-2026-07-01'],
        fallbacks: 'default',
        output_config: { effort: 'medium' },
        tools,
        messages,
        ...(container ? { container } : {}),
      });
      if (msg.container && msg.container.id) container = msg.container.id;
      // Search results can come back in web search blocks or, with the search tool's
      // built-in filtering, inside code execution output, so collect every
      // cookinglight.com link from the tool results.
      for (const block of msg.content) {
        if (block.type === 'text') continue;
        for (const m of JSON.stringify(block).matchAll(/https?:\/\/(?:www\.)?cookinglight\.com\/[^\s"'<>\\)]+/g)) {
          seen.add(m[0].replace(/[?#].*$/, '').replace(/\/$/, '').replace(/^http:/, 'https:').replace('//cookinglight.com', '//www.cookinglight.com'));
        }
      }
      if (msg.stop_reason !== 'pause_turn') break;
      messages.push({ role: 'assistant', content: msg.content });
    }
  } catch (err) {
    throw apiError(err);
  }
  if (msg.stop_reason === 'refusal') throw new ExtractError(422, "Couldn't find recipes for those items. Try picking different ones.");
  const text = msg.content.filter(b => b.type === 'text').map(b => b.text).join('\n');
  const pickSet = new Set(picks.map(p => p.toLowerCase()));
  const proposed = parseJsonArray(text);
  const recipes = proposed
    .map(r => ({
      title: String(r.title || '').slice(0, 120),
      url: String(r.url || ''),
      uses: (Array.isArray(r.uses) ? r.uses : []).map(String).filter(u => pickSet.has(u.toLowerCase())),
      alsoNeed: (Array.isArray(r.alsoNeed) ? r.alsoNeed : []).map(s => String(s).slice(0, 60)).slice(0, 10),
      minutes: Number(r.minutes) > 0 ? Math.round(Number(r.minutes)) : null,
    }))
    .filter(r => {
      let u;
      try { u = new URL(r.url); } catch { return false; }
      const clean = `https://www.cookinglight.com${u.pathname}`.replace(/\/$/, '');
      return r.title && u.hostname.endsWith(RECIPE_SITE) && seen.has(clean);
    });
  // Counts that explain an empty result: links the search returned, recipes Claude proposed.
  const debug = { searchLinks: seen.size, proposed: proposed.length, stop: msg.stop_reason, blocks: [...new Set(msg.content.map(b => b.type))].join(','), dropped: proposed.map(r => r.url).filter(u => !recipes.some(k => k.url === u)), sample: [...seen].slice(0, 40), text: text.slice(0, 2000), queries: msg.content.filter(b => b.type === 'server_tool_use').map(b => JSON.stringify(b.input)).slice(0, 12) };
  return { recipes, debug };
}

export function checkCode(request, env) {
  if (!env.SITE_CODE) return null;
  if (request.headers.get('x-site-code') === env.SITE_CODE) return null;
  return json({ error: 'Enter the access code first.' }, 401);
}

export function json(body, status = 200, headers = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { 'content-type': 'application/json; charset=utf-8', ...headers },
  });
}
