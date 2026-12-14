# opencast Website (`opencast-website`)

Unified marketing + support/privacy site: Next.js (App Router, TypeScript), HeroUI v3, Tailwind CSS v4, and Lucide icons, built with `output: "export"`. A thin Cloudflare Worker (`worker/index.ts`) fronts the static assets in `out/` and encodes host-based behavior for **both** custom domains.

## Hostnames and routes

One worker, two hostnames (Workers Custom Domains):

| Host | Path | Behavior |
|---|---|---|
| `opencast.mobile` | `/` | Home page |
| `opencast.mobile` | `/support`, `/privacy` | Served directly |
| `opencast.mobile` | `/app-store` | 302 → App Store listing |
| `opencast.mobile` | `/testflight` | TestFlight landing page |
| `opencast.mobile` | anything else | 404 with the designed not-found page (`src/app/not-found.tsx`) |
| `support.opencast.mobile` | `/` | Support page body |
| `support.opencast.mobile` | `/support`, `/privacy` | Served directly (App Store support/privacy URLs) |
| `support.opencast.mobile` | `/health` | `200 ok` |
| `support.opencast.mobile` | anything else | 404 with support page body |
| both | `/app/help/*.json` | Versioned in-app help content (`application/json`, `max-age=300`; plain 404 when missing) |
| both | `/tour/*.mp4` | The Worker serves single byte ranges for video seeking. Posters and audio use static delivery. |
| both | non-GET/HEAD | 405 |

These URLs are referenced by `OpenCast/App/OpenCastConstants.swift` and `fastlane/metadata/en-US/{marketing_url,privacy_url,support_url}.txt` — do not change semantics without checking those.

## Build / develop / deploy

Yarn only (never npm/npx; no `package-lock.json`). The repository root pins
Yarn 4 and owns the single `yarn.lock`; `yarn install` anywhere in the repo
installs every workspace.

```bash
yarn dev        # next dev (Next routes only, no worker logic)
yarn build      # next build → static export in out/
yarn sync-screenshots # regenerate committed responsive assets from fastlane output
yarn sync-brand-assets # regenerate icons + social card from the app icon (macOS + Xcode)
yarn preview    # next build && wrangler dev :8787 (full worker behavior)
yarn deploy     # sync screenshots, build, and deploy both custom domains
yarn typecheck  # app tsc + worker tsc
yarn lint
```

`yarn preview` exercises the marketing host. It does **not** exercise the
support host: Wrangler's dev proxy rewrites the worker's `request.url`
host to the local address, so `url.hostname === "support.opencast.mobile"` never
matches locally and every request falls through to the marketing branch (a
`Host:` header or `curl --resolve` does not change this). Verify support-host
behavior against the deployed site instead — `curl -s https://support.opencast.mobile/health`
should print `ok`, and an unknown path should return 404 with the support body.

## In-app help content

`public/app/help/v1.json` is the canonical, remotely updatable Help document
the iOS app renders natively (Settings › Help and the "How this works…" footer
links). The app ships a byte-identical fallback at
`OpenCast/Resources/HelpContent.json`, refreshed by `scripts/sync-help-content.sh`
at the repository root; `scripts/preflight.sh` fails when the two drift.

- `yarn check:help` (`scripts/validate-help.mjs`, no dependencies) enforces the
  contract: `schemaVersion` 1, second-precision ISO 8601 UTC dates, unique slug
  ids, resolvable `related` ids, per-block required fields, and `https:` or
  `mailto:` links on public hosts only. `yarn build` runs it first and CI runs
  it as its own step.
- Block types: `heading`, `paragraph`, `bullets`, `callout`, `link`. Paragraph,
  bullet, and callout text accept inline Markdown. The app renders unknown block
  types as nothing and hides topics whose `minAppBuild` exceeds its build, so
  content can lead app releases. Bump the top-level `updatedAt` on every edit —
  the app only adopts a document that is newer than the one it has.
- The worker serves the route on both hosts before the support-host 404
  fallback, so the directory does **not** need a `run_worker_first` negation.

## Appearance

The shared header and illustrated homepage use midnight blue in both modes.
Reading surfaces follow the operating system. The icon gallery initially
follows the same preference. Its Light and Dark controls only change the
preview and never persist a setting. The palette lives in `src/app/globals.css`.
Keep the viewport theme color in `layout.tsx` matched to the header.

## Brand assets

Run `yarn workspace @opencast/website sync-brand-assets` on macOS after an
icon, illustration or hero phone change. This renders the iOS Default and Dark renditions
of `OpenCast/Resources/AppIcon.icon` at 1024px with Icon Composer’s embedded
`ictool`. Set `OPENCAST_ICTOOL` to its path for a nonstandard Xcode install.
The similarly named tool on the xcrun path cannot export images.

Commit the regenerated `public/brand/` and `public/opengraph-image.jpg`.
The script downsamples the favicons, flattens the Apple touch icon onto
navy and copies the nine light and dark @3x previews from the app's
`AppIconPreviews` asset group. The 1200 × 630 social card uses the Default
icon, desktop sunset and `public/tour/hero.webp`. Next.js gives the shared
image a new URL when its contents change.

To refresh the landscapes, export the Sunset, Portrait and Moonrise scenes
from Blender as `twilight.png`, `portrait.png` and `nightfall.png`. Run
`OPENCAST_LANDSCAPES=/absolute/path/to/renders yarn workspace @opencast/website sync-brand-assets`
to resize the three renders for standard and high-density displays. A regular
brand sync uses the existing WebP files.

The stills also cover first paint, reduced motion, data saver and layer
load failures. The moving scenes use the Blender passes in
`public/brand/landscape/` and camera coordinates in
`src/lib/landscape.generated.json` and `src/lib/stars.generated.json`.
Refresh all three together after editing the landscape. The browser
loads the relevant crop near the viewport and
releases its layers when the section leaves that area.

## Product tour

- `sync-screenshots` regenerates the content-hashed WebP sources in
  `public/screenshots/` and the TypeScript manifest from the uncaptioned
  iPad Library grid. It uses the matching
  Apple device frames in the fastlane fixtures. Set `SKIP_SCREENSHOT_SYNC=1`
  to deploy with the committed assets when the capture inputs are unavailable.
- The two iPhone stills in `public/tour/` are independent of App Store
  screenshot updates. To refresh them, supply unframed 1320 × 2868 PNGs
  named `hero.png` (Now Playing) and `up-next.png` (queue) in one directory
  and run `OPENCAST_PHONE_STILLS=/absolute/path yarn workspace @opencast/website sync-screenshots`.
- To refresh the four silent, captioned demos, run
  `yarn workspace @opencast/website sync-films /absolute/path/to/gallery`
  with ffmpeg installed. Use the gallery directory containing the individual
  MP4 and PNG pairs for `a-jump`, `b-one-word`, `c-sound-lab` and `d-up-next`.
  The script writes 590 × 1280 H.264 films and WebP posters to `public/tour/`.
  It versions each pair by content in `src/lib/films.generated.ts`.
  Commit the manifest and media together. Check the duration and text
  alternatives against the cuts and verify playback on mobile and desktop.
- The sound preview is an exact copy of the app's CC0 Vinyl Scratch cue.
  It comes from Freesound sound 647583 by Espinho123, released under Creative Commons 0.
  Keep media local and load it only on request.

## Layout notes

- `worker/index.ts` — the entire dynamic surface (~60 lines). HTML responses get `cache-control: public, max-age=300`.
- `wrangler.jsonc` `run_worker_first` — any **new top-level `public/` file or directory must be added to the negation list**, or the support host will swallow it into its 404 handling. `/_next/*` must stay negated.
- `public/_headers` — immutable caching for `/_next/static/*`.
- `vendor/apple-app-store-badges/` — Apple's official badge pack, stored in Git LFS (`git lfs pull` before copying, or you will ship a 130-byte pointer). `public/badges/app-store-badge-black.svg` and `-white.svg` are verbatim copies of the US-UK lockups; `AppStoreBadge.tsx` uses the white lockup against the dark illustrated background.
- `public/brand/` — generated app-icon renditions; see [Brand assets](#brand-assets).
- `public/screenshots/` — generated responsive images. See [Product tour](#product-tour).
- Copy on the support/privacy pages is the App Store–facing support contract and privacy policy (effective date June 21, 2026); change wording deliberately.
