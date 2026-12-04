import { HeroScene } from "./hero-scene";
import styles from "./hero.module.css";
import { Machine } from "./machine";

export default function Home() {
  return (
    <main>
      <section className={styles.hero} aria-labelledby="title">
        <HeroScene intro={<HeroIntro />} features={<HeroFeatures />} />
      </section>
      <Machine />
    </main>
  );
}

function HeroIntro() {
  return (
    <div className={styles.intro}>
      <h1 id="title">Moonpool</h1>
      <p className={styles.tagline}>
        Linux VMs your coding agent <span>can control.</span>
      </p>
      <p className={styles.lead}>
        Moonpool gives your agent a Linux workspace on your Mac. Its runtime can
        boot the VM, run commands, and roll back edits through Swift or the{" "}
        <code>mp</code> CLI.
      </p>
      <p className={styles.examples}>
        <a className={styles.examplesLink} href="#machine">
          See Swift / CLI examples
        </a>
      </p>
      <div className={styles.actions}>
        <a
          className={`${styles.github} ${styles.label}`}
          href="https://github.com/MarvinAmador7/moonpool"
        >
          View on GitHub <span aria-hidden="true">↗</span>
        </a>
        <a className={styles.examplesLink} href="https://x.com/marv_amador">
          Follow on X
        </a>
      </div>
    </div>
  );
}

function HeroFeatures() {
  return (
    <dl className={styles.featureLabels}>
      <div>
        <dt className={styles.label}>
          <svg
            className={styles.featureIcon}
            viewBox="0 0 54 40"
            aria-hidden="true"
            focusable="false"
          >
            <path className={styles.dim} d="m3 20 16 7 16-7M3 26l16 7 16-7" />
            <path d="m3 14 16-7 16 7-16 7z" />
            <path
              className={styles.accent}
              d="M28 29h13a7 7 0 0 0 0-14h-3m4-4-4 4 4 4"
            />
          </svg>
          Reversible workspaces
        </dt>
        <dd>
          Btrfs snapshots let agents checkpoint, branch, and roll back workspace
          changes.
        </dd>
      </div>
      <div>
        <dt className={styles.label}>
          <svg
            className={styles.featureIcon}
            viewBox="0 0 54 40"
            aria-hidden="true"
            focusable="false"
          >
            <path
              className={styles.dim}
              d="M6 11 16 6l10 5v18l-10 5-10-5zM6 11l10 5 10-5m-10 5v18"
            />
            <path d="M30 5v30" strokeDasharray="2 4" />
            <circle className={styles.accent} cx="44" cy="13" r="6" />
            <path className={styles.accent} d="M44 19v14h-4m4-5h-4" />
          </svg>
          Host-controlled networking
        </dt>
        <dd>
          Guests have no network card. The macOS broker controls outbound access
          and adds credentials.
        </dd>
      </div>
      <div>
        <dt className={styles.label}>
          <svg
            className={styles.featureIcon}
            viewBox="0 0 54 40"
            aria-hidden="true"
            focusable="false"
          >
            <path className={styles.dim} d="M5 29v6h44v-6M9 29h36" />
            <path d="m14 10 13-5 13 5v9l-13 5-13-5zM14 10l13 5 13-5m-13 5v9" />
            <path className={styles.accent} d="M27 22v9m-3-3 3 3 3-3" />
          </svg>
          Hardware-backed isolation
        </dt>
        <dd>
          Each guest runs its own Linux kernel on Apple’s
          Virtualization.framework, without shared host folders.
        </dd>
      </div>
    </dl>
  );
}
