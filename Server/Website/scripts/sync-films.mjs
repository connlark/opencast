import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import sharp from "sharp";

const website = path.resolve(import.meta.dirname, "..");
const gallery = process.argv[2];
if (!gallery) throw new Error("Pass the path to the gallery directory containing the MP4 and PNG pairs.");
const tour = path.join(website, "public/tour");
const films = {
  skip: "a-jump",
  search: "b-one-word",
  sound: "c-sound-lab",
  queue: "d-up-next",
};

const manifest = {};
for (const [name, source] of Object.entries(films)) {
  const master = path.join(gallery, source);
  const output = path.join(tour, name);
  execFileSync("ffmpeg", [
    "-v", "error", "-y", "-i", master + ".mp4", "-an", "-map_metadata", "-1", "-map_chapters", "-1",
    "-vf", "scale=590:1280:flags=lanczos,setsar=1", "-pix_fmt", "yuv420p",
    "-c:v", "libx264", "-crf", "21", "-preset", "slow", "-movflags", "+faststart", output + ".mp4",
  ]);
  await sharp(master + ".png")
    .resize(590, 1280, { fit: "fill" })
    .webp({ quality: 90, effort: 6, smartSubsample: true })
    .toFile(output + ".webp");
  const version = createHash("sha256")
    .update(readFileSync(output + ".mp4"))
    .update(readFileSync(output + ".webp"))
    .digest("hex").slice(0, 12);
  manifest[name] = {
    src: `/tour/${name}.mp4?v=${version}`,
    poster: `/tour/${name}.webp?v=${version}`,
  };
  console.log(`Generated ${name} film and poster from ${source}.`);
}

writeFileSync(
  path.join(website, "src/lib/films.generated.ts"),
  `export const filmAssets = ${JSON.stringify(manifest, null, 2)} as const;\n`
);
