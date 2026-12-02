import styles from "./walkthrough.module.css";

const setup = String.raw`mp vm create --template node22 --name demo --boot >/dev/null
printf 'def add(a, b):\n    return a - b\n' |
  mp vm exec demo --stdin -- tee /work/calc.py >/dev/null
WS=$(mp ws open demo /work | jq -er .result.ws)`;

const edit = String.raw`$ mp ws begin demo "$WS" fix-add >/dev/null
$ mp vm exec demo --cwd /work --ws "$WS" -- sh -c \
    "sed -i 's/a - b/a + b/' calc.py"
$ mp vm exec demo --cwd /work -- \
    python3 -B -c 'import calc; print(calc.add(2, 3))'`;

const diff = `$ mp ws diff demo "$WS" | jq -c '.result.changes[] | {path, kind}'`;

const exportPatch = `$ mp ws export demo "$WS" fix-add fix-add.mppatch >/dev/null
$ ls fix-add.mppatch`;

const rollback = String.raw`$ mp ws rollback demo "$WS" fix-add >/dev/null
$ mp vm exec demo --cwd /work -- \
    python3 -B -c 'import calc; print(calc.add(2, 3))'`;

export function Walkthrough() {
  return (
    <section className={styles.section} aria-labelledby="walkthrough">
      <header className={styles.header}>
        <h2 id="walkthrough">
          From VM <span>to patch.</span>
        </h2>
        <p>
          Checkpoint a workspace, run a change, and export it to your Mac. A
          rollback restores the guest workspace and leaves the exported patch on
          the host.
        </p>
      </header>

      <figure className={styles.terminal}>
        <figcaption>
          This offline replay applies a one-line fix from a recorded Claude Code
          run.
        </figcaption>
        <div className={styles.step}>
          <h3>Run the edit</h3>
          <pre>
            <code>
              {edit}
              {"\n"}
              <span className={styles.output}>5</span>
            </code>
          </pre>
        </div>
        <div className={styles.step}>
          <h3>Inspect and export</h3>
          <pre>
            <code>
              {diff}
              {"\n"}
              <span className={styles.output}>
                {'{"path":"calc.py","kind":"modified"}'}
              </span>
              {"\n"}
              {exportPatch}
              {"\n"}
              <span className={styles.output}>fix-add.mppatch</span>
            </code>
          </pre>
        </div>
        <div className={styles.step}>
          <h3>Roll back</h3>
          <pre>
            <code>
              {rollback}
              {"\n"}
              <span className={styles.output}>-1</span>
            </code>
          </pre>
        </div>
      </figure>

      <details className={styles.setup}>
        <summary>Setup and cleanup</summary>
        <p>
          Run this in a fresh directory with <code>mp</code>, <code>jq</code>,
          and a registered <code>node22</code> btrfs template. Use an available
          VM name in place of <code>demo</code> if needed.
        </p>
        <pre>
          <code>{setup}</code>
        </pre>
        <p>When you’re done, destroy the demo VM.</p>
        <pre>
          <code>mp vm destroy demo</code>
        </pre>
      </details>
    </section>
  );
}
