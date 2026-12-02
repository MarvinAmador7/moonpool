import styles from "./agent-library.module.css";

const steps = [
  {
    title: "Start with the repo",
    description:
      "Boot a template with the checkout and its tools already in place.",
    swift: `let vm = try await pool.create(
  .init(name: "test-fix",
    source: .template("project"))
)
try await vm.boot()`,
    cli: `mp vm create --template project \\
  --name test-fix --boot`,
  },
  {
    title: "Run the tests",
    description:
      "The test command runs inside Linux. The runtime gets stdout, stderr, and the exit status back on the Mac.",
    swift: `let result = try await vm.run([
  "make", "-C", "/work/repo",
  "test"
])`,
    cli: `mp vm exec test-fix -- \\
  make -C /work/repo test`,
  },
  {
    title: "Park between turns",
    description:
      "Free the VM’s memory while the agent waits. Wake it when there’s more work.",
    swift: `try await vm.park()
// On the next turn
try await vm.wake()`,
    cli: `mp vm park test-fix
# On the next turn
mp vm wake test-fix`,
  },
];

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
      <figure id="agent-examples" className={styles.example}>
        <figcaption>
          Run on your Mac
          <fieldset className={styles.switcher}>
            <legend className={styles.visuallyHidden}>Example interface</legend>
            {["Swift", "CLI"].map((mode) => (
              <label key={mode}>
                <input
                  type="radio"
                  name="agent-example"
                  value={mode}
                  defaultChecked={mode === "Swift"}
                />
                <span>{mode}</span>
              </label>
            ))}
          </fieldset>
        </figcaption>
        <ol>
          {steps.map((step) => (
            <li key={step.title}>
              <h3>{step.title}</h3>
              <p>{step.description}</p>
              <div className={styles.snippets}>
                <pre className={styles.swift}>
                  <code>{step.swift}</code>
                </pre>
                <pre className={styles.cli}>
                  <code>{step.cli}</code>
                </pre>
              </div>
            </li>
          ))}
        </ol>
      </figure>
    </section>
  );
}
