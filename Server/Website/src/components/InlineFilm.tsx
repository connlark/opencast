"use client";

import { useIsSSR } from "@react-aria/ssr";
import { Pause, Play } from "lucide-react";
import Image from "next/image";
import { useId, useRef, useState, type ReactNode } from "react";
import { AppStoreBadge } from "./AppStoreBadge";

type Film = {
  src: string;
  poster: string;
  title: string;
  description: string;
};

export function InlineFilm({ film, children: heroCopy }: { film: Film; children?: ReactNode }) {
  const native = useIsSSR();
  const toggleId = useId();
  const player = useRef<HTMLVideoElement>(null);
  const playButton = useRef<HTMLButtonElement>(null);
  const [state, setState] = useState<"idle" | "playing" | "paused" | "failed">("idle");
  const [time, setTime] = useState(0);
  const [duration, setDuration] = useState(0);
  const playing = state === "playing";
  const started = playing || state === "paused";
  const Icon = playing ? Pause : Play;
  const action = playing ? "Pause" : started ? "Resume" : "Play";

  function finish(result: "idle" | "failed") {
    if (player.current?.parentElement?.matches(":focus-within")) {
      playButton.current?.focus({ preventScroll: true });
    }
    setState(result);
  }

  function toggle() {
    const video = player.current;
    if (!video) return;
    if (!video.paused) {
      video.pause();
      return;
    }
    if (video.error) video.load();
    void video.play().catch((error) => {
      if (error.name !== "AbortError") finish("failed");
    });
  }

  const media = (
    <div className={`inline-film ${heroCopy ? "hero-phone" : "cover"}`} data-started={started}>
      {heroCopy ? (
        <Image
          src="/tour/hero.webp"
          width={784}
          height={1600}
          alt="Orbit Report playing in opencast, with chapter controls and ad breaks marked in red on the timeline"
          loading="eager"
          fetchPriority="high"
        />
      ) : (
        <Image src={film.poster} width={590} height={1280} alt="" />
      )}
      <video
        ref={player}
        id={native ? toggleId : undefined}
        controls={native}
        controlsList="nofullscreen"
        poster={native ? (heroCopy ? "/tour/hero.webp" : film.poster) : undefined}
        src={film.src}
        muted
        playsInline
        preload="none"
        aria-label={film.description}
        onPlay={(event) => {
          const active = event.currentTarget;
          if (active.paused) return;
          document.querySelectorAll<HTMLVideoElement>(".inline-film video").forEach((video) => {
            if (video !== active && !video.paused) video.pause();
          });
        }}
        onPlaying={() => setState("playing")}
        onPause={(event) => {
          if (!event.currentTarget.ended && playing) setState("paused");
        }}
        onEnded={() => finish("idle")}
        onError={() => finish("failed")}
        onDurationChange={(event) => setDuration(event.currentTarget.duration)}
        onTimeUpdate={(event) => setTime(event.currentTarget.currentTime)}
      />
      {!native && (!heroCopy || state !== "idle") && (
        <button
          ref={heroCopy ? undefined : playButton}
          id={toggleId}
          className="film-toggle"
          aria-label={`${action} ${film.title}`}
          onClick={toggle}
        >
          <span className="play-icon"><Icon aria-hidden="true" /></span>
          {!started && <span className="runtime">0:18</span>}
        </button>
      )}
      {started && duration > 0 && (
        <input
          type="range"
          aria-label={`Seek ${film.title}`}
          aria-valuetext={`${Math.round(time)} seconds`}
          max={duration}
          step="0.1"
          value={time}
          style={{ backgroundSize: `${100 * time / duration}% 3px, 100% 3px` }}
          onChange={(event) => {
            const next = event.currentTarget.valueAsNumber;
            if (player.current) player.current.currentTime = next;
            setTime(next);
          }}
        />
      )}
      {state === "failed" && <span role="status">Couldn’t play. Tap to retry.</span>}
    </div>
  );

  if (!heroCopy) {
    return (
      <>
        {media}
        <h3>{native ? film.title : <label htmlFor={toggleId}>{film.title}</label>}</h3>
      </>
    );
  }

  const watchLabel = (
    <>
      <span className="play-icon"><Icon aria-hidden="true" /></span>
      <span className="watch-label">
        {started ? <>{action}<span className="sr-only"> video</span></> : "Watch it skip"}
      </span>
    </>
  );

  return (
    <>
      <div className="hero-copy">
        {heroCopy}
        <div className="hero-actions">
          <AppStoreBadge />
          {native ? (
            <a className="watch" href={`#${toggleId}`}>{watchLabel}</a>
          ) : (
            <button className="watch" onClick={toggle} ref={playButton}>{watchLabel}</button>
          )}
        </div>
      </div>
      {media}
    </>
  );
}
