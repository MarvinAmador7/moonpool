import styles from "./architecture.module.css";

const guestGlyph = [
  "  .------.",
  " / :::::/|",
  "+------+ |",
  "| >_   | /",
  "+------+/",
].join("\n");

const brokerGlyph = [
  "  .::::.",
  " :      :",
  ":   ##   :",
  " :      :",
  "  '::::'",
].join("\n");

const apiGlyph = ["     .", "   .:::.", "  :: + ::", "   ':::'", "     '"].join(
  "\n",
);

export function Architecture() {
  return (
    <section className={styles.section} aria-labelledby="architecture">
      <div className={styles.wrap}>
        <div className={styles.overview}>
          <header className={styles.header}>
            <h2 id="architecture">
              One path <span>out.</span>
            </h2>
            <p>
              Each agent runs in a Linux VM on Apple’s Virtualization.framework.
              Moonpool’s Rust guest agent and Swift host daemon communicate over
              a virtual socket.
            </p>
          </header>

          <figure className={styles.diagram}>
            <figcaption>A model API request</figcaption>
            <ol className={styles.flow} aria-label="Request path">
              <li>
                <div className={styles.node}>
                  <pre className={styles.glyph} aria-hidden="true">
                    {guestGlyph}
                  </pre>
                  <div>
                    <h3>Linux guest</h3>
                    <p>
                      The coding agent calls the loopback proxy at{" "}
                      <code>127.0.0.1:3128</code>. The VM has no network card.
                    </p>
                  </div>
                </div>
                <span className={styles.hop}>virtio-vsock</span>
              </li>
              <li>
                <div className={`${styles.node} ${styles.host}`}>
                  <pre className={styles.glyph} aria-hidden="true">
                    {brokerGlyph}
                  </pre>
                  <div>
                    <h3>macOS host</h3>
                    <p>
                      <code>moonpoold</code> checks the destination, method, and
                      path against the VM’s rules and adds the API key on the
                      Mac.
                    </p>
                  </div>
                </div>
                <span className={styles.hop}>HTTPS</span>
              </li>
              <li>
                <div className={styles.node}>
                  <pre className={styles.glyph} aria-hidden="true">
                    {apiGlyph}
                  </pre>
                  <div>
                    <h3>Model API</h3>
                    <p>
                      The provider sees the identity tied to the host’s API key.
                    </p>
                  </div>
                </div>
              </li>
            </ol>
            <p className={styles.note}>
              Package registries can use an allowlisted <code>CONNECT</code>{" "}
              tunnel with byte limits on the encrypted stream.
            </p>
          </figure>
        </div>

        <div className={styles.benchmarks}>
          <h3>Measured on an M4 Pro Mac mini</h3>
          <dl>
            <div>
              <dt>Cold boot</dt>
              <dd className={styles.value}>
                144–180 <span>ms</span>
              </dd>
              <dd>To first guest response. 2 GiB VM, three runs.</dd>
            </div>
            <div>
              <dt>Idle wake</dt>
              <dd className={styles.value}>
                161 <span>ms</span>
              </dd>
              <dd>To first command. 1 GiB VM, median of 70 idle wakes.</dd>
            </div>
            <div>
              <dt>Workspace rollback</dt>
              <dd className={styles.value}>
                3.6 <span>ms</span>
              </dd>
              <dd>Median for a 13-file change using btrfs snapshots.</dd>
            </div>
          </dl>
        </div>
      </div>
    </section>
  );
}
