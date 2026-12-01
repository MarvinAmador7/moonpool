# Moonpool website

Use Node.js 22 or newer.

```sh
cd site
npm ci
npm run dev
```

Open [localhost:3000](http://localhost:3000). The home page lives in `app/page.tsx`, its styles in `app/hero.module.css`, and the ASCII renderer in `app/ascii-scene.ts`.

From `site/`, run `npm run lint` and `npm run typecheck` to check the source, or `npm run format` to format it with Biome. Run `npm run build` followed by `npm start` to serve the production build.
