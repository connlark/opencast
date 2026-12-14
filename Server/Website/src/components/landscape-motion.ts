function scintillate(star: HTMLElement) {
  const elevation = Math.max(20, Math.min(90, Number(star.dataset.elevation)));
  const variance = 0.032 * Math.sin(elevation * Math.PI / 180) ** (-11 / 6);
  const logVariance = Math.log1p(variance);
  const noise = Array.from({ length: 128 }, () =>
    Math.sqrt(-2 * Math.log(1 - Math.random())) * Math.cos(2 * Math.PI * Math.random())
  );
  const opacity = noise.map((sample, i) => {
    const next = noise[(i + 1) % noise.length];
    const after = noise[(i + 2) % noise.length];
    const gaussian = (sample + 2 * next + after) / Math.sqrt(6);
    const intensity = Math.exp(Math.sqrt(logVariance) * gaussian - logVariance / 2);
    return Math.min(1, 0.78 * intensity);
  });
  opacity.push(opacity[0]);
  return star.animate({ opacity }, {
    duration: noise.length * (120 + 90 * Math.random()), iterations: Infinity,
  });
}

export function animateLandscape(scene: HTMLElement) {
  const animations = Array.from(scene.querySelectorAll<HTMLElement>("[data-elevation]"), scintillate);
  function move(layer: string, frames: Keyframe[], duration: number, options?: KeyframeAnimationOptions) {
    const image = scene.querySelector(`[data-layer="${layer}"] img`);
    if (!image) return;
    const motion = image.animate(frames, {
      duration, iterations: Infinity, direction: "alternate", easing: "ease-in-out", ...options,
    });
    animations.push(motion);
  }

  move("clouds", [{ transform: "translateX(-1.6%)" }, { transform: "translateX(1.6%)" }],
    46000, { delay: -23000 });
  move("ripples", [
    { transform: "translateX(-0.35%) scaleX(1.01)", opacity: 0.74 },
    { transform: "translateX(0.35%) scaleX(1.025)", opacity: 1 },
  ], 6800);
  for (const [i, period] of [2750, 3910, 4870].entries()) {
    move(`glint${i}`, [
      { transform: "translate(-1.4%, -0.4%) scaleX(.91)", opacity: 0.33 },
      { transform: "translate(1.4%, 0.65%) scaleX(1.07)", opacity: 1 },
    ], period, { delay: -1900 * (i + 1) });
  }
  move("canoe", [
    { transform: "translateX(-260%)", opacity: 0 },
    { offset: 0.09, opacity: 1 },
    { offset: 0.90, opacity: 1 },
    { transform: "translateX(510%)", opacity: 0 },
  ], 132000, { direction: "normal", easing: "linear", delay: -44500 });
  move("canoe", [{ translate: "0 -1.8%" }, { translate: "0 2.8%" }], 2100);
  move("meteor", [
    { transform: "translate(90%, -87%)", opacity: 0 },
    { offset: 0.019, transform: "translate(0, 0)", opacity: 1 },
    { offset: 0.037, transform: "translate(-24%, 23%)", opacity: 0 },
    { opacity: 0 },
  ], 23500, { direction: "normal", easing: "linear", delay: -20000 });

  const poses = Array.from({ length: 36 }, (_, i) => ({
    transform: `translate(${-(i % 12) * 100 / 12}%, ${-Math.floor(i / 12) * 100 / 3}%)`,
    easing: "steps(1, end)",
  }));
  move("dome", poses, 14000, { easing: "linear" });
  return () => animations.forEach(animation => animation.cancel());
}

const depth: Record<string, number> = {
  sky: 0, meteor: 0, clouds: 0.12, peaks: 0.3, shore: 0.7, dome: 0.7,
  west: 1, east: 1,
};

export function followScroll(scene: HTMLElement, height: number, night: boolean) {
  const planes = Array.from(scene.querySelectorAll<HTMLElement>("[data-layer]"), element => ({
    element, distance: depth[element.dataset.layer!] ?? 0.5,
  }));
  const area = scene.parentElement!;
  let frame = 0;

  function paint() {
    frame = 0;
    const bounds = area.getBoundingClientRect();
    const scale = scene.offsetHeight / height;
    const travel = night ? bounds.bottom - innerHeight : -bounds.top;
    const progress = Math.max(0, Math.min(1, travel / bounds.height));
    const offset = 22 * progress * scale;
    for (const { element, distance } of planes) {
      element.style.translate = `0 ${offset * (1 - distance)}px`;
    }
  }

  function schedule() {
    if (!frame) frame = requestAnimationFrame(paint);
  }

  const resize = new ResizeObserver(schedule);
  resize.observe(area);
  window.addEventListener("scroll", schedule, { passive: true });
  paint();
  return () => {
    resize.disconnect();
    cancelAnimationFrame(frame);
    window.removeEventListener("scroll", schedule);
  };
}
