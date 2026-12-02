import styles from "./agent-library.module.css";

export function AgentLibrary() {
  return (
    <section className={styles.section} aria-labelledby="agent-library">
      <header className={styles.header}>
        <h2 id="agent-library">
          A VM your agent <span>can drive.</span>
        </h2>
        <p>
          Give your coding agent its own Linux VM for editing code and running
          tests. On the Mac, its runtime can manage the VM with the Moonpool
          Swift library or run <code>mp</code> commands from a shell.
        </p>
      </header>
      <figure className={styles.example}>
        <figcaption>
          From the agent runtime <span>Swift on macOS</span>
        </figcaption>
        <ol>
          <li>
            <h3>Start with the repo</h3>
            <p>
              Boot a template with the checkout and its tools already in place.
            </p>
            <pre>
              <code>{`let vm = try await pool.create(
  .init(name: "test-fix",
    source: .template("project"))
)
try await vm.boot()`}</code>
            </pre>
          </li>
          <li>
            <h3>Run the tests</h3>
            <p>
              The runtime gets stdout, stderr, and an exit status to decide what
              to try next.
            </p>
            <pre>
              <code>{`let result = try await vm.run([
  "make", "-C", "/work/repo",
  "test"
])`}</code>
            </pre>
          </li>
          <li>
            <h3>Park between turns</h3>
            <p>
              Free the VM’s memory while the agent waits. Wake it when there’s
              more work.
            </p>
            <pre>
              <code>
                {`try await vm.park()
`}
                <span>{"// On the next turn"}</span>
                {`
try await vm.wake()`}
              </code>
            </pre>
          </li>
        </ol>
      </figure>
    </section>
  );
}
