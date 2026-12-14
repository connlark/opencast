"use client";

import { Volume2 } from "lucide-react";
import { useRef, useState } from "react";

export function SkipSound() {
  const sound = useRef<HTMLAudioElement>(null);
  const [failed, setFailed] = useState(false);

  return (
    <>
      <audio ref={sound} src="/tour/vinyl-scratch.m4a" preload="none" />
      <button
        className="skip-sound"
        onClick={async () => {
          if (!sound.current) return;
          sound.current.currentTime = 0;
          try {
            await sound.current.play();
            setFailed(false);
          } catch {
            setFailed(true);
          }
        }}
      >
        <Volume2 aria-hidden="true" /> Play Vinyl Scratch
      </button>
      {failed && <span role="status"> Couldn’t play the sound.</span>}
    </>
  );
}
