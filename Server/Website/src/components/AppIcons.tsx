"use client";

import Image from "next/image";
import { Moon, Sun } from "lucide-react";
import { useState, useSyncExternalStore } from "react";

const icons = ["Ember", "Ocean", "Sunset", "Honey", "Rose", "Violet", "Lagoon", "Fern", "Abyss"];

type Mode = "light" | "dark";
const preference = "(prefers-color-scheme: dark)";

function watchAppearance(update: () => void) {
  const query = window.matchMedia(preference);
  query.addEventListener("change", update);
  return () => query.removeEventListener("change", update);
}

export function AppIcons() {
  const [preview, setPreview] = useState<Mode>();
  const dark = useSyncExternalStore(
    watchAppearance,
    () => window.matchMedia(preference).matches,
    () => false
  );
  const mode = preview ?? (dark ? "dark" : "light");

  return (
    <section className="icons" aria-labelledby="icons-title" data-mode={mode}>
      <div className="site-shell">
        <div className="icons-heading">
          <div>
            <h2 id="icons-title">Pick an icon.</h2>
            <p>Find all nine in Settings › Look &amp; Feel › App Icon.</p>
          </div>
          <div className="mode" role="group" aria-label="Icon preview">
            {(["light", "dark"] as const).map((value) => (
              <button key={value} aria-pressed={mode === value} onClick={() => setPreview(value)}>
                {value === "light" ? <Sun aria-hidden="true" /> : <Moon aria-hidden="true" />}
                {value === "light" ? "Light" : "Dark"}
              </button>
            ))}
          </div>
        </div>
        <ul>
          {icons.map((name) => (
            <li key={name}>
              <Image src={`/brand/${name.toLowerCase()}-${mode}.png`} alt="" width={94} height={94} />
              {name}
            </li>
          ))}
        </ul>
      </div>
    </section>
  );
}
