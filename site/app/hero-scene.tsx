"use client";

import { useEffect, useRef, useState } from "react";
import { playAsciiScene } from "./ascii-scene";
import styles from "./hero.module.css";

export function HeroScene() {
  const canvasRef = useRef<HTMLCanvasElement>(null);
  const buttonRef = useRef<HTMLButtonElement>(null);
  const sceneRef = useRef<ReturnType<typeof playAsciiScene>>(null);
  const [paused, setPaused] = useState(false);

  useEffect(() => {
    const canvas = canvasRef.current;
    const button = buttonRef.current;
    if (!canvas || !button) return;

    const scene = playAsciiScene(canvas);
    if (!scene) return;

    sceneRef.current = scene;
    button.hidden = false;
    return () => {
      scene.dispose();
      sceneRef.current = null;
      button.hidden = true;
    };
  }, []);

  function toggleMotion() {
    const scene = sceneRef.current;
    if (scene) setPaused(scene.toggle());
  }

  return (
    <figure className={styles.art}>
      <canvas
        ref={canvasRef}
        width={780}
        height={680}
        role="img"
        aria-label="Animated ASCII artwork with a sharply cut opening at the center."
      />
      <button
        ref={buttonRef}
        className={styles.motion}
        type="button"
        onClick={toggleMotion}
        hidden
      >
        {paused ? "Resume motion" : "Pause motion"}
      </button>
    </figure>
  );
}
