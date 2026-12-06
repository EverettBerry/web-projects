import { flyerItems } from '../_lib/flipp.js';
import { shopRiteItems } from '../_lib/lrwc.js';
import { checkCode, extractItems, ExtractError, json, LIST_PROMPT } from '../_lib/extract.js';

const dollars = p => (!p ? '' : p.includes('$') ? p : `$${p}`);

// GET /api/ad?flyer=123&store=Stop%20%26%20Shop -> every item on sale in one circular,
// with a short name, the deal as printed and an aisle.
// Flipp circulars have numeric ids; ShopRite weeks from the deal blog are "lrwc-<post id>".
export async function onRequestGet({ request, env, waitUntil }) {
  const denied = checkCode(request, env);
  if (denied) return denied;
  const url = new URL(request.url);
  const flyer = url.searchParams.get('flyer') || '';
  const store = (url.searchParams.get('store') || 'grocery store').slice(0, 60);
  if (!/^(lrwc-)?\d{1,12}$/.test(flyer)) return json({ error: 'Pick a weekly ad first.' }, 400);

  // A circular doesn't change during its week, so each one is read once.
  const cache = caches.default;
  const cacheKey = new Request(`${url.origin}/api/ad-cache/v2/${flyer}`);
  const hit = await cache.match(cacheKey);
  if (hit) return hit;

  let raw;
  try {
    raw = flyer.startsWith('lrwc-') ? await shopRiteItems(flyer.slice(5)) : await flyerItems(flyer);
  } catch (err) {
    return json({ error: "Couldn't load that weekly ad right now. Try again later, or use screenshots." }, 502);
  }
  const lines = raw.slice(0, 400).map((r, id) => `${id} | ${r.name} | ${dollars(r.price) || 'no price'} | ${r.notes}`).join('\n');
  let items = [];
  if (lines) {
    try {
      items = await extractItems(env, [{ type: 'text', text: LIST_PROMPT(store, lines) }], 'low');
    } catch (err) {
      if (err instanceof ExtractError) return json({ error: err.message }, err.status);
      throw err;
    }
  }
  const validTo = raw.map(r => r.validTo).filter(Boolean).sort()[0] || null;
  const res = json({ items: items.map(({ id, ...i }) => i), validTo }, 200, { 'cache-control': 'public, max-age=21600' });
  waitUntil(cache.put(cacheKey, res.clone()));
  return res;
}
