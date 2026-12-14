"use client";

import Image from "next/image";
import { useEffect, useRef, useState, type ReactNode } from "react";
import layouts from "@/lib/landscape.generated.json";
import stars from "@/lib/stars.generated.json";
import { animateLandscape, followScroll } from "./landscape-motion";

type View = keyof typeof layouts;

export function Landscape({ night = false, children }: { night?: boolean; children: ReactNode }) {
  const host = useRef<HTMLDivElement>(null);
  const [view, setView] = useState<View>();

  useEffect(() => {
    const connection = (navigator as Navigator & { connection?: { saveData: boolean } }).connection;
    if (connection?.saveData) return;

    const motion = matchMedia("(prefers-reduced-motion: no-preference)");
    const portrait = matchMedia("(max-width: 46rem)");
    const cropped = matchMedia(night ? "(max-width: 35rem)" : "(max-width: 108rem)");
    const element = host.current!;
    let visible = false;
    function update() {
      const playing = visible && !document.hidden && motion.matches;
      if (!playing) setView(undefined);
      else if (night) setView(cropped.matches ? "inlet" : "moonrise");
      else if (portrait.matches) setView("portrait");
      else setView(cropped.matches ? "sunset" : "panorama");
    }

    const observer = new IntersectionObserver(([entry]) => {
      visible = entry.isIntersecting;
      update();
    }, { rootMargin: "120px 0px" });
    observer.observe(element);
    motion.addEventListener("change", update);
    portrait.addEventListener("change", update);
    cropped.addEventListener("change", update);
    document.addEventListener("visibilitychange", update);
    return () => {
      observer.disconnect();
      motion.removeEventListener("change", update);
      portrait.removeEventListener("change", update);
      cropped.removeEventListener("change", update);
      document.removeEventListener("visibilitychange", update);
    };
  }, [night]);

  return (
    <div className="sky" ref={host} aria-hidden="true">
      {children}
      {view && <Layers key={view} view={view} />}
    </div>
  );
}

function Layers({ view }: { view: View }) {
  const ref = useRef<HTMLDivElement>(null);
  const [ready, setReady] = useState(false);
  const night = view === "inlet" || view === "moonrise";
  const width = night ? 4050 : view === "portrait" ? 1180 : 3240;
  const height = view === "portrait" ? 1580 : 1080;

  useEffect(() => {
    const scene = ref.current!;
    let disposed = false;
    const images = Array.from(scene.querySelectorAll("img"));
    Promise.allSettled(images.map(image => image.decode())).then(results => {
      if (!disposed && results.every(result => result.status === "fulfilled")) setReady(true);
    });
    return () => { disposed = true; };
  }, []);

  useEffect(() => {
    if (!ready) return;
    const scene = ref.current!;
    const stop = animateLandscape(scene);
    const detach = followScroll(scene, height, night);
    return () => {
      stop();
      detach();
    };
  }, [ready, height, night]);

  return (
    <div
      className="landscape"
      ref={ref}
      data-ready={ready}
      style={{ width: `max(100cqw, ${100 * width / height}cqh)`, aspectRatio: `${width} / ${height}` }}
    >
      {Object.entries(layouts[view]).map(([name, { file, x, y, w, h }]) => (
        <span
          key={name}
          data-layer={name}
          style={{
            left: `${100 * x / width}%`,
            top: `${100 * y / height}%`,
            width: `${100 * w / width}%`,
            height: `${100 * h / height}%`,
          }}
        >
          <Image
            src={`/brand/landscape/${file}.webp`}
            alt=""
            width={w}
            height={h}
            loading="eager"
            fetchPriority="low"
          />
          {name === "sky" && (
            <Stars left={900 - width / 2 + x} top={1080 - height + y} width={w} height={h} night={night} />
          )}
        </span>
      ))}
    </div>
  );
}

function Stars({ left, top, width, height, night }: {
  left: number; top: number; width: number; height: number; night: boolean;
}) {
  return stars.map(({ x, y, radius, rays, Sundown, Moonlight }) => {
    const u = x - left, v = y - top;
    if (u < -radius || v < -radius || u > width + radius || v > height + radius) return null;
    return (
      <span
        key={`${x},${y}`}
        className={rays ? "star guide-star" : "star"}
        data-elevation={(940 - y) / 16}
        style={{
          left: `${100 * u / width}%`,
          top: `${100 * v / height}%`,
          width: `${100 * radius * (rays ? 2 : 4) / width}%`,
          color: night ? Moonlight : Sundown,
        }}
      />
    );
  });
}
