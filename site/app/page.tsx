import { HeroScene } from "./hero-scene";
import styles from "./hero.module.css";

export default function Home() {
  return (
    <main>
      <section className={styles.hero} aria-labelledby="title">
        <div className={`${styles.stage} ${styles.wrap}`}>
          <div className={styles.intro}>
            <p className={styles.wordmark}>Moonpool</p>
            <h1 id="title">
              Isolated Linux VMs <span>for macOS.</span>
            </h1>
            <p className={styles.lead}>
              Give each coding agent its own micro-VM on Apple Silicon. Network
              access and API credentials stay under your Mac’s control.
            </p>
            <a
              className={styles.github}
              href="https://github.com/MarvinAmador7/moonpool"
            >
              View on GitHub
            </a>
          </div>
          <HeroScene />
        </div>
        <dl className={`${styles.features} ${styles.wrap}`}>
          <div>
            <dt>Hardware-backed isolation</dt>
            <dd>
              Apple’s Virtualization.framework runs each guest with its own
              Linux kernel, without host directory shares or a guest network
              card.
            </dd>
          </div>
          <div>
            <dt>Host-controlled networking</dt>
            <dd>
              The macOS broker allows only configured destinations and adds API
              credentials on the host.
            </dd>
          </div>
          <div>
            <dt>Reversible workspaces</dt>
            <dd>
              Btrfs snapshots let agents checkpoint, branch, inspect diffs, and
              roll back changes inside the VM.
            </dd>
          </div>
        </dl>
      </section>
    </main>
  );
}
