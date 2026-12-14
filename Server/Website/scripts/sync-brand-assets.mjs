#!/usr/bin/env node
import { execFileSync } from "node:child_process";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  rmSync,
} from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import sharp from "sharp";

const websiteDir = path.resolve(import.meta.dirname, "..");
const resources = path.resolve(websiteDir, "../../OpenCast/Resources");
const iconDocument = path.join(resources, "AppIcon.icon");
const previews = path.join(resources, "Assets.xcassets/AppIconPreviews");
const publicDir = path.join(websiteDir, "public");
const brandDir = path.join(publicDir, "brand");
const ictool =
  process.env.OPENCAST_ICTOOL ??
  "/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool";

if (!existsSync(ictool)) {
  throw new Error("Set OPENCAST_ICTOOL to Icon Composer’s embedded ictool on macOS.");
}

async function renderMaster(workDir, rendition) {
  // Rendering directly at favicon size loses the mark’s thin inner arc.
  const file = path.join(workDir, `${rendition}.png`);
  execFileSync(ictool, [
    iconDocument,
    "--export-image",
    "--output-file", file,
    "--platform", "iOS",
    "--rendition", rendition,
    "--width", "1024",
    "--height", "1024",
    "--scale", "1",
  ]);
  const { width, height } = await sharp(file).metadata();
  if (width !== 1024 || height !== 1024) {
    throw new Error(`Expected a 1024px ${rendition} icon, got ${width}×${height}.`);
  }
  return file;
}

function copyPickerIcons() {
  const sets = readdirSync(previews).filter((name) => name.endsWith(".imageset"));
  for (const set of sets) {
    const base = path.basename(set, ".imageset");
    const name = base.replace(/^AppIconPreview-/, "").toLowerCase();
    for (const mode of ["light", "dark"]) {
      copyFileSync(
        path.join(previews, set, `${base}-${mode}@3x.png`),
        path.join(brandDir, `${name}-${mode}.png`)
      );
    }
  }
  return sets.length;
}

async function writeTouchIcon(master) {
  // iOS fills transparent corners with white before applying the Home Screen mask.
  const background = Buffer.from(`<svg xmlns="http://www.w3.org/2000/svg" width="180" height="180">
    <defs><linearGradient id="navy" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="#111f3b"/>
      <stop offset="1" stop-color="#0d111c"/>
    </linearGradient></defs>
    <rect width="180" height="180" fill="url(#navy)"/>
  </svg>`);
  const icon = await sharp(master).resize(180).png().toBuffer();
  await sharp(background)
    .composite([{ input: icon }])
    .png({ compressionLevel: 9 })
    .toFile(path.join(brandDir, "apple-touch-icon-180.png"));
}

async function writeLandscapes(directory) {
  const sizes = {
    twilight: [3240, 6480],
    portrait: [1652, 2832],
    nightfall: [2430, 4860],
  };
  for (const [name, widths] of Object.entries(sizes)) {
    const master = sharp(path.join(directory, name + ".png"));
    for (const width of widths) {
      await master.clone().resize(width)
        .webp({ quality: 91, effort: 5, smartSubsample: true })
        .toFile(path.join(brandDir, `${name}-${width}.webp`));
    }
  }
}

async function writeSocialCard(master) {
  const phone = await sharp(path.join(publicDir, "tour/hero.webp")).png().toBuffer();
  const icon = await sharp(master).resize(292).png().toBuffer();
  const art = Buffer.from(`<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink"
      width="2400" height="1260" viewBox="0 0 1200 630">
    <text x="358" y="357" text-anchor="middle" font-family="System Font" font-size="112"
          font-weight="725" letter-spacing="-5" fill="#fffbf2">opencast</text>
    <g transform="rotate(7 924.5 437.5)">
      <defs><filter id="shadow"><feGaussianBlur stdDeviation="28"/></filter></defs>
      <rect x="744" y="75" width="365" height="745" rx="62" fill="#05101a" opacity=".7" filter="url(#shadow)"/>
      <image x="742" y="65" width="365" height="745" xlink:href="data:image/png;base64,${phone.toString("base64")}"/>
    </g>
  </svg>`);
  const frame = await sharp(path.join(brandDir, "twilight-6480.webp"))
    .resize({ height: 1260 })
    .extract({ left: 814, top: 0, width: 2400, height: 1260 })
    .composite([{ input: icon, left: 568, top: 176 }, { input: art }])
    .png().toBuffer();
  await sharp(frame)
    .resize(1200, 630)
    .jpeg({ quality: 92, mozjpeg: true, chromaSubsampling: "4:4:4" })
    .toFile(path.join(publicDir, "opengraph-image.jpg"));
}

const workDir = mkdtempSync(path.join(tmpdir(), "opencast-brand-"));
try {
  const masters = {
    light: await renderMaster(workDir, "Default"),
    dark: await renderMaster(workDir, "Dark"),
  };
  mkdirSync(brandDir, { recursive: true });
  for (const [mode, master] of Object.entries(masters)) {
    for (const size of [32, 192]) {
      await sharp(master)
        .resize(size)
        .png({ compressionLevel: 9 })
        .toFile(path.join(brandDir, `icon-${mode}-${size}.png`));
    }
  }
  const count = copyPickerIcons();
  await writeTouchIcon(masters.light);
  if (process.env.OPENCAST_LANDSCAPES) {
    await writeLandscapes(process.env.OPENCAST_LANDSCAPES);
  }
  await writeSocialCard(masters.light);
  console.log(`Updated favicons, ${count} icon pairs, Apple touch icon and social card.`);
} finally {
  rmSync(workDir, { recursive: true, force: true });
}
