import styles from "./agent-library.module.css";

export function AgentLibrary() {
  return (
    <section className={styles.section} aria-labelledby="agent-library">
      <header className={styles.header}>
        <h2 id="agent-library">
          A library <span>for agents.</span>
        </h2>
        <p>
          An agent runtime calls Moonpool from the Mac through the Swift API or
          a Unix socket. The coding agent’s commands run inside its own Linux
          VM.
        </p>
      </header>

      <dl className={styles.operations}>
        <div>
          <dt>Start from a template</dt>
          <dd>Set CPU, memory, and outbound network rules for each VM.</dd>
        </div>
        <div>
          <dt>Run a command</dt>
          <dd>
            Stream output and get exit status and resource usage back as data.
          </dd>
        </div>
        <div>
          <dt>Inspect or undo changes</dt>
          <dd>
            See which files changed, export a patch, or roll back the workspace.
          </dd>
        </div>
      </dl>
    </section>
  );
}
