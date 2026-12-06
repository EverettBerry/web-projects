# The Weekly Special

Lists everything on sale in a grocery store's weekly ad, lets you pick the items you want to cook with, and finds Cooking Light recipes that use them, with a shopping list.

- `public/index.html` is the whole site.
- `functions/api/` are Cloudflare Pages Functions:
  - `stores` lists grocery circulars near a ZIP code, from Flipp (plus ShopRite, below).
  - `ad` loads one circular and has Claude give each item a short name, its deal and an aisle.
  - `read-ad` does the same from uploaded ad screenshots or pasted ad text, for stores neither source carries.
  - `recipes` has Claude search cookinglight.com (web search limited to that site) for recipes using the picked items. Only links that came back from the search are kept.

ShopRite isn't on Flipp, and shoprite.com blocks automated visits. Its ad comes from the weekly "ShopRite Coupon Deals – Week of …" post on Living Rich With Coupons, read through that blog's public WordPress API (`functions/_lib/lrwc.js`). The site links back to the post.

Neither Flipp nor the blog is an official API. If either changes, that store's ad stops loading and the screenshot option still works.

## Deploy on Cloudflare Pages

1. In the Cloudflare dashboard, go to **Workers & Pages → Create → Pages → Connect to Git** and pick `EverettBerry/web-projects`.
2. Build settings:
   - Production branch: the branch this code is on
   - Root directory: `weekly-special`
   - Build command: `npm install`
   - Build output directory: `public`
3. Under **Settings → Variables and Secrets**, add the secret `ANTHROPIC_API_KEY`: an API key from console.anthropic.com. The site has no sign-in, so anyone with the link uses this key; set a monthly spend limit in the Console.
4. Deploy. Every push to the branch redeploys.

## Costs

Each ad load or screenshot read is one Claude Opus 5.5 request, roughly 10 to 15 cents. Each recipe search is one request with up to eight web searches and four page fetches, roughly 15 to 25 cents. Hosting is free on Cloudflare's free plan.

## Run locally

```
npm install
echo 'ANTHROPIC_API_KEY=sk-ant-...' > .dev.vars
npm run dev
```
