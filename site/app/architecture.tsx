import styles from "./architecture.module.css";

export function Architecture() {
  return (
    <section className={styles.section} aria-labelledby="architecture">
      <div className={styles.wrap}>
        <header className={styles.header}>
          <h2 id="architecture">How Moonpool works</h2>
          <p>
            Apple’s Virtualization.framework runs each Linux guest. A Rust
            process inside the VM talks to the Swift daemon on the Mac over
            virtio-vsock.
          </p>
        </header>

        <figure className={styles.diagram}>
          <figcaption>A model API request</figcaption>
          <ol className={styles.flow} aria-label="Request path">
            <li className={styles.step}>
              <div className={styles.node}>
                <h3>Linux guest</h3>
                <p>
                  The coding agent calls a loopback proxy. The VM has no network
                  card or shared host folders.
                </p>
              </div>
              <span className={styles.hop}>virtio-vsock</span>
            </li>
            <li className={styles.step}>
              <div className={`${styles.node} ${styles.host}`}>
                <h3>macOS host</h3>
                <p>
                  <code>moonpoold</code> checks the destination, method, and
                  path against the VM’s rules and adds the API key on the Mac.
                </p>
              </div>
              <span className={styles.hop}>HTTPS</span>
            </li>
            <li className={styles.step}>
              <div className={styles.node}>
                <h3>Model API</h3>
                <p>
                  The provider sees the identity tied to the host’s API key.
                </p>
              </div>
            </li>
          </ol>
          <p className={styles.note}>
            Package registries can use an allowlisted <code>CONNECT</code>{" "}
            tunnel with byte limits on the encrypted stream.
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
