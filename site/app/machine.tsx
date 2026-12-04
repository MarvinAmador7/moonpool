"use client";

import { type CSSProperties, useEffect, useRef, useState } from "react";
import styles from "./machine.module.css";

type StepId = "boot" | "run" | "rollback" | "model" | "park" | "wake";
type LabelId =
  | "guest"
  | "memory"
  | "workspace"
  | "vsock"
  | "broker"
  | "key"
  | "api"
  | "runtime"
  | "store";

const steps: {
  id: StepId;
  key: string;
  text: string;
  swift: string;
  cli: string;
  metric?: { value: string; unit: string; note: string };
  labels: LabelId[];
}[] = [
  {
    id: "boot",
    key: "Boot",
    text: "Clone a template that already holds the repo and its tools, then boot it.",
    swift: `let vm = try await pool.create(
  .init(name: "test-fix",
    source: .template("project"))
)
try await vm.boot()`,
    cli: `mp vm create --template project \\
  --name test-fix --boot`,
    metric: {
      value: "144–180",
      unit: "ms",
      note: "Cold boot to first guest response. 2 GiB VM, three runs.",
    },
    labels: ["store", "guest", "workspace"],
  },
  {
    id: "run",
    key: "Run",
    text: "The command runs inside Linux. Stdout, stderr and the exit status come back to the Mac.",
    swift: `let result = try await vm.run([
  "make", "-C", "/work/repo",
  "test"
])`,
    cli: `mp vm exec test-fix -- \\
  make -C /work/repo test`,
    labels: ["runtime", "broker", "guest"],
  },
  {
    id: "rollback",
    key: "Roll back",
    text: "The workspace keeps btrfs snapshots, so an edit that went wrong is undone in place.",
    swift: `try await vm.guestCall("ws.rollback", [
  "ws": "ws-1",
  "to": "try-fix"
])`,
    cli: "mp ws rollback test-fix ws-1 try-fix",
    metric: {
      value: "3.6",
      unit: "ms",
      note: "Median rollback of a 13-file change.",
    },
    labels: ["workspace"],
  },
  {
    id: "model",
    key: "Call a model",
    text: "The guest has no network card. A request crosses one vsock to the broker on the Mac, which checks it against your rules and attaches the API key.",
    swift: `let rule = EgressRule(
  name: "model",
  upstream: "https://api.anthropic.com",
  paths: ["/v1/messages"],
  inject: .init(secret: "MODEL_KEY",
    header: "x-api-key"))
try vm.setEgress(.init(rules: [rule]))`,
    cli: `mp vm egress test-fix --rule '{
  "name": "model",
  "upstream": "https://api.anthropic.com",
  "paths": ["/v1/messages"],
  "inject": {"secret": "MODEL_KEY",
    "header": "x-api-key"}}'`,
    labels: ["vsock", "broker", "key", "api"],
  },
  {
    id: "park",
    key: "Park",
    text: "Between turns, save the VM to disk and hand its memory back to the Mac.",
    swift: "try await vm.park()",
    cli: "mp vm park test-fix",
    labels: ["memory", "store"],
  },
  {
    id: "wake",
    key: "Wake",
    text: "Bring it back, processes and all, when there is more work.",
    swift: "try await vm.wake()",
    cli: "mp vm wake test-fix",
    metric: {
      value: "161",
      unit: "ms",
      note: "To first command. 1 GiB VM, median of 70 idle wakes.",
    },
    labels: ["memory", "guest"],
  },
];

const stepSeconds = 5.4;

export function Machine() {
  const [index, setIndex] = useState(0);
  const [mode, setMode] = useState<"Swift" | "CLI">("Swift");
  const [run, setRun] = useState(0);
  const [auto, setAuto] = useState(false);
  const [touched, setTouched] = useState(false);
  const stageRef = useRef<HTMLDivElement>(null);
  const step = steps[index];

  // Play through the six moves once, the first time the machine is on screen.
  useEffect(() => {
    const stage = stageRef.current;
    if (!stage || !("IntersectionObserver" in window)) return;
    if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) return;
    const observer = new IntersectionObserver(
      ([entry]) => {
        if (!entry.isIntersecting) return;
        observer.disconnect();
        setRun((count) => count + 1);
        setAuto(true);
      },
      { threshold: 0.45 },
    );
    observer.observe(stage);
    return () => observer.disconnect();
  }, []);

  useEffect(() => {
    if (!auto) return;
    const timer = window.setTimeout(() => {
      const next = (index + 1) % steps.length;
      if (next === 0) setAuto(false);
      setIndex(next);
      setRun((count) => count + 1);
    }, stepSeconds * 1000);
    return () => window.clearTimeout(timer);
  }, [auto, index]);

  function choose(id: StepId) {
    setAuto(false);
    setTouched(true);
    setIndex(steps.findIndex((item) => item.id === id));
    setRun((count) => count + 1);
  }

  return (
    <section
      id="machine"
      className={styles.section}
      aria-labelledby="machine-title"
    >
      <div className={styles.wrap}>
        <h2 id="machine-title" className={styles.title}>
          A VM your agent <span>can drive.</span>
        </h2>
        <div
          ref={stageRef}
          className={styles.stage}
          data-step={step.id}
          data-power={step.id === "park" ? "parked" : "on"}
        >
          <figure className={styles.art}>
            <Scene key={run} labels={step.labels} onPick={choose} />
          </figure>

          <div className={styles.deck}>
            <fieldset className={styles.keys}>
              <legend className={styles.visuallyHidden}>
                Drive the machine
              </legend>
              {steps.map((item) => (
                <button
                  key={item.id}
                  type="button"
                  aria-pressed={item.id === step.id}
                  onClick={() => choose(item.id)}
                >
                  {item.key}
                  {auto && item.id === step.id && (
                    <i
                      style={{ animationDuration: `${stepSeconds}s` }}
                      aria-hidden="true"
                    />
                  )}
                </button>
              ))}
            </fieldset>

            <div
              className={styles.readout}
              aria-live={touched ? "polite" : "off"}
            >
              <div key={step.id} className={styles.readoutBody}>
                {step.metric && (
                  <p className={styles.metric}>
                    {step.metric.value} <span>{step.metric.unit}</span>
                  </p>
                )}
                <p className={styles.text}>{step.text}</p>
                {step.metric && (
                  <p className={styles.note}>
                    {step.metric.note} Measured on an M4 Pro Mac mini.
                  </p>
                )}
              </div>
              <div className={styles.code}>
                <fieldset className={styles.switcher}>
                  <legend className={styles.visuallyHidden}>
                    Example interface
                  </legend>
                  {(["Swift", "CLI"] as const).map((name) => (
                    <label key={name}>
                      <input
                        type="radio"
                        name="machine-example"
                        value={name}
                        checked={mode === name}
                        onChange={() => setMode(name)}
                      />
                      <span>{name}</span>
                    </label>
                  ))}
                </fieldset>
                <pre>
                  <code>{mode === "Swift" ? step.swift : step.cli}</code>
                </pre>
              </div>
            </div>
          </div>
        </div>
      </div>
    </section>
  );
}

/* ---------------------------------------------------------------------------
 * The drawing. Everything is placed on an isometric grid (x runs down-right,
 * y down-left, z up) and projected here, so parts line up by construction.
 * ------------------------------------------------------------------------ */

const unit = 28;
const cos = 0.866;

function screen(x: number, y: number, z = 0): [number, number] {
  return [
    Math.round((x - y) * cos * unit * 10) / 10,
    Math.round(((x + y) * 0.5 - z) * unit * 10) / 10,
  ];
}

type Point = [number, number, number?];

function points(...list: Point[]) {
  return list.map(([x, y, z]) => screen(x, y, z).join(",")).join(" ");
}

function path(z: number, ...list: [number, number][]) {
  return `M${list.map(([x, y]) => screen(x, y, z).join(",")).join("L")}`;
}

function Box({
  x,
  y,
  z = 0,
  w,
  d,
  h,
  tone,
}: {
  x: number;
  y: number;
  z?: number;
  w: number;
  d: number;
  h: number;
  tone: string;
}) {
  const top = z + h;
  return (
    <g className={styles[tone]}>
      <polygon
        className={styles.l}
        points={points(
          [x, y + d, top],
          [x + w, y + d, top],
          [x + w, y + d, z],
          [x, y + d, z],
        )}
      />
      <polygon
        className={styles.r}
        points={points(
          [x + w, y, top],
          [x + w, y + d, top],
          [x + w, y + d, z],
          [x + w, y, z],
        )}
      />
      <polygon
        className={styles.t}
        points={points(
          [x, y, top],
          [x + w, y, top],
          [x + w, y + d, top],
          [x, y + d, top],
        )}
      />
    </g>
  );
}

/** Text lying flat on a top face, reading along the x axis. */
function Silk({
  x,
  y,
  z = 0,
  children,
  className = styles.silk,
}: {
  x: number;
  y: number;
  z?: number;
  children: string;
  className?: string;
}) {
  const [sx, sy] = screen(x, y, z);
  return (
    <text
      className={className}
      transform={`matrix(${cos},0.5,${-cos},0.5,${sx},${sy})`}
    >
      {children}
    </text>
  );
}

/** A flat dot on a top face: a via, a screw, an LED. */
function Dot({
  x,
  y,
  z = 0,
  r = 3,
  className,
}: {
  x: number;
  y: number;
  z?: number;
  r?: number;
  className: string;
}) {
  const [sx, sy] = screen(x, y, z);
  return <ellipse className={className} cx={sx} cy={sy} rx={r} ry={r * 0.58} />;
}

/** Chip legs: short strokes leaving all four sides of a footprint. */
function legs(x: number, y: number, w: number, d: number, z = 0) {
  const out = 0.26;
  let segments = "";
  for (let a = x + 0.2; a < x + w - 0.05; a += 0.3) {
    segments +=
      path(z, [a, y - out], [a, y]) + path(z, [a, y + d], [a, y + d + out]);
  }
  for (let b = y + 0.2; b < y + d - 0.05; b += 0.3) {
    segments +=
      path(z, [x - out, b], [x, b]) + path(z, [x + w, b], [x + w + out, b]);
  }
  return segments;
}

const well = { x: 5, y: 2, w: 9, d: 9, depth: 0.9 };
const island = { x: 6.35, y: 3.35, w: 6.3, d: 6.3 };
const stack = { x: 7, y: 7.55, w: 2.6, d: 1.6 };
const store = { x: 1.2, y: 4.6, w: 2.8, d: 2.8 };

// The wires. Each is drawn once as a trace and reused by the moving pulses.
const wire = {
  control: path(0.02, [9.3, 15.2], [9.3, 11.4], [16.7, 11.4], [16.7, 9.85]),
  bridge: path(
    0.02,
    [15.2, 8.35],
    [10.9, 8.35],
    [10.9, 7.2],
    [9, 7.2],
    [9, 6.8],
  ),
  vault: path(0.02, [16.7, 4.9], [16.7, 6.85]),
  out: path(0.02, [18.2, 8.35], [21.8, 8.35]),
};

function delta(from: [number, number], to: [number, number]) {
  return {
    "--fx": `${(from[0] - to[0]).toFixed(1)}px`,
    "--fy": `${(from[1] - to[1]).toFixed(1)}px`,
  } as CSSProperties;
}

const cloneFlight = delta(screen(2.6, 6, 1), screen(8.3, 8.35, 0.33));
const stateFlight = delta(screen(11.3, 5.25, 0.6), screen(2.6, 6, 1.12));

const labels: {
  id: LabelId;
  lead?: string;
  text: string;
  from: [number, number, number];
  to: [number, number];
  anchor: "start" | "middle" | "end";
  step: StepId;
}[] = [
  {
    id: "store",
    text: "Templates",
    from: [2.6, 6, 1],
    to: [-82, 18],
    anchor: "end",
    step: "boot",
  },
  {
    id: "guest",
    text: "Linux guest",
    from: [8.4, 5.4, 1.22],
    to: [73, -36],
    anchor: "middle",
    step: "run",
  },
  {
    id: "memory",
    text: "Memory",
    from: [11.3, 5.25, 1.15],
    to: [147, 38],
    anchor: "start",
    step: "park",
  },
  {
    id: "broker",
    text: "moonpoold",
    from: [16.7, 8.35, 0.65],
    to: [203, 74],
    anchor: "start",
    step: "model",
  },
  {
    id: "key",
    text: "API key",
    from: [16.7, 4.05, 0.85],
    to: [307, 130],
    anchor: "start",
    step: "model",
  },
  {
    id: "api",
    text: "Model API",
    from: [23, 8.35, 0.3],
    to: [355, 506],
    anchor: "middle",
    step: "model",
  },
  {
    id: "vsock",
    lead: "One wire: ",
    text: "vsock",
    from: [13.3, 8.35, 0],
    to: [120, 506],
    anchor: "start",
    step: "model",
  },
  {
    id: "workspace",
    text: "Workspace",
    from: [7.6, 8.6, 0.8],
    to: [-18, 506],
    anchor: "end",
    step: "rollback",
  },
  {
    id: "runtime",
    text: "Agent runtime",
    from: [8.2, 16.9, 0.3],
    to: [-211, 506],
    anchor: "middle",
    step: "run",
  },
];

function Scene({
  labels: active,
  onPick,
}: {
  labels: LabelId[];
  onPick: (id: StepId) => void;
}) {
  const pick = (id: StepId) => ({ className: styles.part, "data-pick": id });
  const floor = -well.depth;
  const opening = points(
    [well.x, well.y],
    [well.x + well.w, well.y],
    [well.x + well.w, well.y + well.d],
    [well.x, well.y + well.d],
  );

  return (
    // biome-ignore lint/a11y/useKeyWithClickEvents: the parts are pointer shortcuts for the keys beside the drawing, which are the keyboard path.
    <svg
      viewBox="-360 -58 850 582"
      role="img"
      aria-label="A machined board standing for the Mac. A Linux guest sits on an island in a well cut through its middle, joined to the rest by a single bridge. On the Mac side are the moonpoold broker chip, a vault holding the API key, a stack of templates, and ports to the agent runtime and the model API."
      onClick={(event) => {
        const part = (event.target as Element).closest("[data-pick]");
        if (part) onPick(part.getAttribute("data-pick") as StepId);
      }}
    >
      <defs>
        <clipPath id="machine-well">
          <polygon points={opening} />
        </clipPath>
      </defs>

      {/* The Mac */}
      <Box x={-0.5} y={-0.5} z={-1.5} w={20} d={14} h={0.4} tone="chassis" />
      <Box x={0} y={0} z={-1.1} w={19} d={13} h={1.1} tone="plate" />
      <path
        className={styles.trace}
        d={
          [0, 1, 2, 3]
            .map((i) =>
              path(
                0.02,
                [1.9 + i * 0.26, 4.6],
                [1.9 + i * 0.26, 0.9 + i * 0.26],
                [14.2 - i * 0.26, 0.9 + i * 0.26],
              ),
            )
            .join("") +
          [0, 1, 2]
            .map((i) =>
              path(
                0.02,
                [8, 12.3 + i * 0.22],
                [2.2 + i * 0.3, 12.3 + i * 0.22],
                [2.2 + i * 0.3, 11.2],
              ),
            )
            .join("") +
          path(0.02, [4, 6], [5, 6]) +
          path(0.02, [17.8, 9.85], [17.8, 11], [18.5, 11]) +
          path(0.02, [17.3, 9.85], [17.3, 11.9], [18.5, 11.9])
        }
      />
      {[0, 1, 2, 3].map((i) => (
        <Dot
          key={`a${i}`}
          className={styles.via}
          x={14.2 - i * 0.26}
          y={0.9 + i * 0.26}
          r={2.2}
        />
      ))}
      {[0, 1, 2].map((i) => (
        <Dot
          key={`b${i}`}
          className={styles.via}
          x={2.2 + i * 0.3}
          y={11.2}
          r={2.2}
        />
      ))}
      {[11, 11.9].map((y) => (
        <Dot key={y} className={styles.via} x={18.5} y={y} r={2.2} />
      ))}
      {[
        [0.6, 0.6],
        [18.4, 0.6],
        [18.4, 12.4],
        [0.6, 12.4],
      ].map(([x, y]) => (
        <Dot key={`${x}${y}`} className={styles.screw} x={x} y={y} r={5.5} />
      ))}
      <Silk x={12.2} y={12.6}>
        MAC · APPLE SILICON
      </Silk>
      <Silk x={5.1} y={1.75}>
        VIRTUALIZATION.FRAMEWORK
      </Silk>
      <path className={`${styles.trace} ${styles.hotRun}`} d={wire.control} />
      <path className={`${styles.trace} ${styles.hotModel}`} d={wire.vault} />
      <path
        className={`${styles.trace} ${styles.hotRun} ${styles.hotModel}`}
        d={path(0.02, [14, 8.35], [15.2, 8.35])}
      />
      <path className={`${styles.trace} ${styles.hotModel}`} d={wire.out} />
      {[1.5, 2.5, 3.5].map((x) => (
        <Can key={x} x={x} y={9.3} />
      ))}

      {/* The key vault */}
      <g {...pick("model")}>
        <Box x={15.8} y={3.2} w={1.8} d={1.7} h={0.85} tone="vault" />
        <g
          className={styles.keyGlyph}
          transform={`matrix(${cos},0.5,${-cos},0.5,${screen(16.15, 4.3, 0.85).join(",")})`}
        >
          <circle cx="6" cy="0" r="5" />
          <path d="M11 0h17m-5 0v6m-5-6v4" />
        </g>
      </g>
      {[15.25, 15.8, 17.15, 17.7].map((x) => (
        <Box key={x} x={x} y={5.75} w={0.36} d={0.62} h={0.2} tone="smd" />
      ))}

      {/* Templates and parked state, on the Mac's disk */}
      <g {...pick("boot")}>
        {[0, 1, 2, 3].map((i) => (
          <Box key={i} {...store} z={i * 0.25} h={0.17} tone="platter" />
        ))}
      </g>
      <g className={styles.state} style={stateFlight}>
        <Box x={2} y={5.5} z={1.05} w={1.2} d={1} h={0.14} tone="lit" />
      </g>

      {/* The moon pool: a well cut through the board, with the guest on an island */}
      <g clipPath="url(#machine-well)">
        <polygon
          className={styles.wellFloor}
          points={points(
            [well.x, well.y, floor],
            [well.x + well.w + 2, well.y, floor],
            [well.x + well.w + 2, well.y + well.d + 2, floor],
            [well.x, well.y + well.d + 2, floor],
          )}
        />
        <polygon
          className={styles.wellWallL}
          points={points(
            [well.x, well.y],
            [well.x + well.w, well.y],
            [well.x + well.w, well.y, floor],
            [well.x, well.y, floor],
          )}
        />
        <polygon
          className={styles.wellWallR}
          points={points(
            [well.x, well.y],
            [well.x, well.y + well.d],
            [well.x, well.y + well.d, floor],
            [well.x, well.y, floor],
          )}
        />
        <Box {...island} z={floor} h={well.depth} tone="island" />
      </g>
      <polygon className={styles.rim} points={opening} />

      {/* The guest */}
      <path
        className={`${styles.trace} ${styles.guestTrace}`}
        d={
          path(
            0.02,
            [11.8, 8.35],
            [10.9, 8.35],
            [10.9, 7.2],
            [9, 7.2],
            [9, 6.8],
          ) +
          path(0.02, [9.8, 4.8], [10.55, 4.8]) +
          path(0.02, [9.8, 5.3], [10.55, 5.3]) +
          path(0.02, [9.8, 5.8], [10.55, 5.8]) +
          path(0.02, [8, 6.8], [8, 7.55]) +
          legs(7, 4, 2.8, 2.8)
        }
      />
      <polygon
        className={styles.ghost}
        points={points([10.5, 9], [12.2, 9], [12.2, 9.42], [10.5, 9.42])}
      />
      <Silk x={6.62} y={9.48} className={styles.guestSilk}>
        NO NETWORK CARD
      </Silk>
      <g {...pick("run")}>
        <Box x={7} y={4} w={2.8} d={2.8} h={0.9} tone="kernel" />
        <g className={styles.kernelLid}>
          <Box
            x={7.35}
            y={4.35}
            z={0.9}
            w={2.1}
            d={2.1}
            h={0.32}
            tone="lidTone"
          />
        </g>
        <Silk x={7.62} y={6.05} z={1.22} className={styles.etch}>
          LINUX
        </Silk>
        <Silk
          x={7.62}
          y={5.35}
          z={1.22}
          className={`${styles.etch} ${styles.prompt}`}
        >
          {">_"}
        </Silk>
      </g>
      <g {...pick("park")} className={`${styles.part} ${styles.memory}`}>
        {[0, 1, 2, 3].map((i) => (
          <g key={i} style={{ "--i": i } as CSSProperties}>
            <Box
              x={10.55 + i * 0.45}
              y={3.9}
              w={0.2}
              d={2.7}
              h={1.15}
              tone="stick"
            />
          </g>
        ))}
      </g>
      <g
        {...pick("rollback")}
        className={`${styles.part} ${styles.stack}`}
        style={cloneFlight}
      >
        {[0, 1, 2].map((i) => (
          <g key={i} className={i === 2 ? styles.snapshot : undefined}>
            <Box {...stack} z={i * 0.22} h={0.14} tone="disk" />
          </g>
        ))}
        <g className={styles.work}>
          <Box {...stack} z={0.66} h={0.14} tone="workTone" />
          <path
            className={styles.edits}
            d={
              path(0.81, [7.4, 7.95], [8.8, 7.95]) +
              path(0.81, [7.4, 8.35], [9.2, 8.35]) +
              path(0.81, [7.4, 8.75], [8.3, 8.75])
            }
          />
        </g>
      </g>
      <Box x={11.8} y={7.9} w={0.85} d={0.9} h={0.32} tone="port" />
      <Dot className={styles.led} x={6.72} y={3.72} r={3.4} />

      {/* The one wire across */}
      <g {...pick("model")}>
        <Box x={12.65} y={8} z={-0.14} w={1.35} d={0.7} h={0.14} tone="lit" />
      </g>

      {/* moonpoold */}
      <path className={styles.trace} d={legs(15.2, 6.85, 3, 3)} />
      <g {...pick("model")}>
        <Box x={15.2} y={6.85} w={3} d={3} h={0.5} tone="chip" />
        <g className={styles.brokerLid}>
          <Box x={15.55} y={7.2} z={0.5} w={2.3} d={2.3} h={0.15} tone="lit" />
        </g>
        <Silk x={15.8} y={8.7} z={0.65} className={styles.etch}>
          MOONPOOLD
        </Silk>
      </g>
      <Box x={18.2} y={7.65} w={0.8} d={1.4} h={0.5} tone="port" />

      {/* Outside the board: the agent's runtime and the model API */}
      <Box x={8} y={12.1} w={2.6} d={0.9} h={0.45} tone="port" />
      <path className={styles.cable} d={path(0.02, [9.3, 13], [9.3, 15.2])} />
      <path className={styles.cable} d={path(0.02, [19, 8.35], [21.8, 8.35])} />
      <g {...pick("run")}>
        <Box x={8} y={15.2} w={2.6} d={2.2} h={0.3} tone="outside" />
        <Silk x={8.3} y={16.5} z={0.3}>
          SWIFT · MP
        </Silk>
      </g>
      <g {...pick("model")}>
        <Box x={21.8} y={7.15} w={2.4} d={2.4} h={0.3} tone="outside" />
        <Silk x={22.3} y={8.55} z={0.3}>
          HTTPS
        </Silk>
      </g>

      {/* What moves */}
      <g className={`${styles.flow} ${styles.flowRun}`}>
        <Pulse d={wire.control} slot={0} />
        <Pulse d={wire.bridge} slot={1} />
        <Pulse d={wire.bridge} slot={3} back tone="reply" />
        <Pulse d={wire.control} slot={4} back tone="reply" />
      </g>
      <g className={`${styles.flow} ${styles.flowModel}`}>
        <Pulse d={wire.bridge} slot={0} back />
        <Pulse d={wire.vault} slot={1} tone="key" />
        <Pulse d={wire.out} slot={2} tone="key" />
        <Pulse d={wire.out} slot={3} back tone="reply" />
        <Pulse d={wire.bridge} slot={4} tone="reply" />
      </g>

      {labels.map((label) => {
        const [x, y] = screen(...label.from);
        const [tx, ty] = label.to;
        return (
          <g
            key={label.id}
            className={`${styles.label} ${active.includes(label.id) ? styles.on : ""}`}
            data-pick={label.step}
          >
            <path d={`M${x},${y}V${ty < y ? ty + 8 : ty - 18}`} />
            <circle cx={x} cy={y} r="2.5" />
            <text x={tx} y={ty} textAnchor={label.anchor}>
              {label.lead && (
                <tspan className={styles.lead}>{label.lead}</tspan>
              )}
              {label.text}
            </text>
          </g>
        );
      })}
    </svg>
  );
}

/** A capacitor: a short can standing on the board. */
function Can({ x, y }: { x: number; y: number }) {
  const [sx, sy] = screen(x, y);
  const r = 8.5;
  const h = 15;
  return (
    <g className={styles.can}>
      <path
        d={`M${sx - r},${sy - h}V${sy}A${r},${r * 0.58} 0 0 0 ${sx + r},${sy}V${sy - h}Z`}
      />
      <ellipse cx={sx} cy={sy - h} rx={r} ry={r * 0.58} />
    </g>
  );
}

/**
 * A light travelling along a wire. A cycle has six equal slots and a pulse is
 * on its wire during one of them; the long gap in the dash pattern keeps it
 * off the wire for the other five, so every pulse shares one clock.
 */
function Pulse({
  d,
  slot,
  back = false,
  tone = "send",
}: {
  d: string;
  slot: number;
  back?: boolean;
  tone?: "send" | "reply" | "key";
}) {
  const offset = back ? -92 - 100 * slot : 100 * slot;
  return (
    <path
      className={`${styles.pulse} ${styles[tone]} ${back ? styles.back : ""}`}
      d={d}
      pathLength={100}
      style={{ "--o": `${offset}px` } as CSSProperties}
    />
  );
}
