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
        <header className={styles.header}>
          <h2 id="architecture">
            Keep API keys <span>outside the VM.</span>
          </h2>
          <p>
            A guest has no network card. When the agent calls a model, the
            request goes through a broker on the Mac. You choose which calls the
            broker can forward.
          </p>
        </header>

        <figure className={styles.diagram}>
          <figcaption>The path of a model request</figcaption>
          <ol className={styles.flow} aria-label="Request path">
            <li>
              <div className={styles.node}>
                <pre className={styles.glyph} aria-hidden="true">
                  {guestGlyph}
                </pre>
                <div>
                  <h3>Linux guest</h3>
                  <p>
                    The agent sends its request to the local proxy at{" "}
                    <code>127.0.0.1:3128</code>.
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
                  <h3>Mac · host broker</h3>
                  <p>
                    <code>moonpoold</code> checks the host, method, and path.
                    For an allowed call, it attaches the host’s API key.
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
                    The provider receives an authenticated request and sends its
                    response back through the broker.
                  </p>
                </div>
              </div>
            </li>
          </ol>
          <p className={styles.note}>
            For package installs, you can allow a <code>CONNECT</code> tunnel to
            a registry and cap the bytes it transfers.
          </p>
        </figure>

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
