/*! Noise and gradient helpers adapted from ascii-magic-art v1.1.0.
 * Copyright (c) 2026 ASCII Magic (ascii-magic.com), MIT.
 * The full license is in public/licenses/ascii-magic-art.txt.
 */

const columns = 122;
const rows = 68;
const ink = " .:-=+*#%@";
const colors = gradient(
  ["#151925", "#475474", "#8b99bd", "#dcd7c6", "#fff2c9"],
  25,
);

function clamp(value: number) {
  return Math.max(0, Math.min(1, value));
}

function smooth(value: number) {
  return value * value * (3 - 2 * value);
}

function lerp(start: number, end: number, fraction: number) {
  return start + (end - start) * fraction;
}

function hash(x: number, y: number, seed: number) {
  let value = (x * 374761393 + y * 668265263 + seed * 2147483647) | 0;
  value = Math.imul(value ^ (value >>> 13), 1274126177);
  return ((value ^ (value >>> 16)) >>> 0) / 4294967296;
}

function noise(x: number, y: number, seed: number) {
  const column = Math.floor(x);
  const row = Math.floor(y);
  const horizontal = smooth(x - column);
  const vertical = smooth(y - row);
  const top = lerp(
    hash(column, row, seed),
    hash(column + 1, row, seed),
    horizontal,
  );
  const bottom = lerp(
    hash(column, row + 1, seed),
    hash(column + 1, row + 1, seed),
    horizontal,
  );
  return lerp(top, bottom, vertical);
}

function gradient(stops: string[], steps: number) {
  const channels = stops.map((color) =>
    [1, 3, 5].map((offset) =>
      Number.parseInt(color.slice(offset, offset + 2), 16),
    ),
  );

  return Array.from({ length: steps }, (_, index) => {
    const position = (index / (steps - 1)) * (channels.length - 1);
    const stop = Math.min(channels.length - 2, Math.floor(position));
    const fraction = position - stop;
    const rgb = channels[stop].map((channel, index) =>
      Math.round(lerp(channel, channels[stop + 1][index], fraction)),
    );
    return `#${rgb.map((channel) => channel.toString(16).padStart(2, "0")).join("")}`;
  });
}

function paint(context: CanvasRenderingContext2D, time: number) {
  const { width, height } = context.canvas;
  const cellWidth = width / columns;
  const cellHeight = height / rows;
  const drift = Math.floor(time * 8);
  context.clearRect(0, 0, width, height);

  for (let row = 8; row < rows - 8; row++) {
    const y = (row - rows / 2) / (rows / 2);
    const pixelY = (row + 0.5) * cellHeight;
    for (let column = 9; column < columns - 9; column++) {
      const x = (column - columns / 2) / (columns / 2);
      const pixelX = column * cellWidth;
      const outline = Math.hypot((x + 0.16 * y) / 0.84, y / 0.68);
      const boundary =
        1 - outline + (noise(column * 0.18, row * 0.21, 43) - 0.48) * 0.25;

      if (boundary < -0.045) {
        const trace = noise(column * 0.052 - drift * 0.052, row * 2.3, 17);
        const reach =
          Math.exp(boundary * 4.1) * smooth(clamp((x + 0.48) * 1.2));
        if (trace * reach > 0.31) {
          const bright = trace > 0.74;
          context.fillStyle = colors[bright ? 7 : 4];
          context.fillText(bright ? "-" : ".", pixelX, pixelY);
        }
        continue;
      }

      // The tilted cut stays empty as the glyphs drift past it.
      const cutX = (x + 0.045) * 0.91 - (y + 0.05) * 0.42;
      const cutY = (x + 0.045) * 0.42 + (y + 0.05) * 0.91;
      const cut = Math.max(Math.abs(cutX) - 0.26, Math.abs(cutY) - 0.31);
      if (cut < 0) continue;

      const grain = noise(column * 0.63 - drift * 0.63, row * 1.84, 76);
      const bands = noise(column * 0.064 - drift * 0.064, row * 0.74, 41);
      const lip = Math.exp(-cut * 15) * smooth(clamp((0.22 - cutY) * 1.9));
      const light = clamp(
        0.14 + grain * 0.32 + bands * 0.22 + lip * 0.42 + y * 0.09,
      );
      const thickness = smooth(clamp((boundary + 0.045) * 4.5));
      const value = light * thickness;
      const glyph =
        ink[Math.min(ink.length - 1, Math.floor(value * ink.length))];
      if (glyph === " ") continue;

      context.fillStyle =
        colors[Math.min(colors.length - 1, Math.floor(value * colors.length))];
      context.fillText(glyph, pixelX, pixelY);
    }
  }
}

export function playAsciiScene(canvas: HTMLCanvasElement) {
  const context = canvas.getContext("2d");
  if (!context) return null;

  context.font = "10px monospace";
  context.textBaseline = "middle";

  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)");
  let paused = false;
  let elapsed = 0;
  let previous: number | null = null;
  let animation = 0;

  const tick = (now: number) => {
    previous ??= now;
    const delta = now - previous;
    if (delta >= 60) {
      elapsed += Math.min(delta, 100) / 1000;
      previous = now;
      paint(context, elapsed * 1.3);
    }
    animation = window.requestAnimationFrame(tick);
  };

  const syncMotion = () => {
    window.cancelAnimationFrame(animation);
    previous = null;
    if (reducedMotion.matches) {
      paint(context, 0);
    } else if (!paused && !document.hidden) {
      animation = window.requestAnimationFrame(tick);
    }
  };

  paint(context, 0);
  syncMotion();
  reducedMotion.addEventListener("change", syncMotion);
  document.addEventListener("visibilitychange", syncMotion);

  return {
    toggle() {
      paused = !paused;
      syncMotion();
      return paused;
    },
    dispose() {
      window.cancelAnimationFrame(animation);
      reducedMotion.removeEventListener("change", syncMotion);
      document.removeEventListener("visibilitychange", syncMotion);
    },
  };
}
