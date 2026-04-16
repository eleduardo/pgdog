# FIPS-oriented builds for PgDog

This document describes how **FIPS-approved cryptography** relates to PgDog, what is **not** covered today, and a practical approach to add a **`fips` Cargo feature**, runtime wiring, Docker/CI, and published images.

PgDog uses **[tokio-rustls](https://github.com/rustls/tokio-rustls)** for async TLS on top of **[rustls](https://github.com/rustls/rustls)**. Tokio-rustls does not implement cryptography itself; FIPS support comes from **rustls** when built with the **`fips`** feature and when the process installs rustls’s **FIPS `CryptoProvider`**.

---

## Current state

- There is **no** dedicated FIPS build, CI job, or Docker variant in the repository today.
- The `pgdog` crate depends on **tokio-rustls**; the resolved stack includes **rustls 0.23** and **aws-lc-rs** / **aws-lc-sys** (see `Cargo.lock`). That is the usual base for optional FIPS builds, but **FIPS is not enabled** unless the `fips` feature is turned on and the FIPS provider is installed at runtime.
- **Non-TLS cryptography** remains in the binary: for example **`md5`**, **`sha1`**, and **SCRAM**-related code paths for the PostgreSQL wire protocol and authentication. Those are **outside** rustls’s FIPS module. A “FIPS” feature in PgDog should be documented as covering **TLS via rustls**, not an unconditional claim that the entire process is FIPS-validated end to end.

---

## What “FIPS” means here

### Rustls / AWS-LC

Rustls documents FIPS usage in its manual:

- **[Using rustls with FIPS-approved cryptography](https://docs.rs/rustls/latest/rustls/manual/fips/index.html)**

That path uses the FIPS **`CryptoProvider`** (via **`default_fips_provider()`**), enables the **`fips`** crate feature on **rustls**, and recommends validating configs with **`ClientConfig::fips()`** / **`ServerConfig::fips()`**. AWS-LC’s FIPS status is described in that documentation (including references to NIST CMVP material).

### Tokio-rustls

**[tokio-rustls](https://github.com/rustls/tokio-rustls)** forwards the **`fips`** feature to rustls (`fips = ["rustls/fips"]` in its `Cargo.toml`). Enabling **`tokio-rustls/fips`** is how PgDog should enable FIPS for TLS without adding a separate direct `rustls` dependency (unless you want one for clarity or version pinning).

---

## Proposed implementation

### 1. Cargo feature on `pgdog`

Add a **`fips`** feature on the `pgdog` crate that enables FIPS-capable rustls:

```toml
# pgdog/Cargo.toml
[features]
fips = ["tokio-rustls/fips"]
```

Keep existing features (for example `tui`) unchanged.

**Dependency hygiene:** Avoid mixing multiple **rustls** versions in the same binary when one is built with **`fips`** and another is not; align transitive versions where practical (`Cargo.lock` may already pull more than one rustls version through different crates).

### 2. Install the FIPS `CryptoProvider` before any TLS use

Per [rustls’s FIPS manual](https://docs.rs/rustls/latest/rustls/manual/fips/index.html), call **`default_fips_provider().install_default()`** as **early as possible** in process startup—before any **`ClientConfig`** / **`ServerConfig`** construction or TLS handshakes.

Example (paths follow current imports that use `tokio_rustls::rustls`):

```rust
#[cfg(feature = "fips")]
{
    tokio_rustls::rustls::crypto::default_fips_provider()
        .install_default()
        .expect("FIPS crypto provider install");
}
```

Place this in `pgdog/src/main.rs` or a small helper invoked from `main`, before the async runtime performs TLS work.

### 3. Runtime validation (optional but recommended)

When **`fips`** is enabled, after building TLS configs in **`pgdog/src/net/tls.rs`**, assert or log:

- **`config.fips()`** is true for client/server configs as appropriate.

Use this for tests, startup checks, or health endpoints rather than panicking in production if you prefer softer error handling.

### 4. Custom certificate verifiers

**`pgdog/src/net/tls.rs`** implements custom **`ServerCertVerifier`** behavior and lists a broad set of **`SignatureScheme`** values (including schemes that may be unacceptable in strict FIPS deployments). FIPS mode in rustls restricts algorithms at the provider level; custom verifiers can still advertise or accept schemes inconsistently with policy.

Under **`#[cfg(feature = "fips")]`**, plan to:

- Prefer rustls’s default FIPS-oriented paths where possible, **or**
- Narrow **`supported_verify_schemes()`** to FIPS-allowed schemes only, with tests.

This is the main **application-level** follow-up beyond Cargo features and `install_default()`.

### 5. Build environment (Docker and local)

FIPS builds compile **aws-lc-rs** / **aws-lc-sys** (and possibly FIPS-specific sys crates depending on the exact versions in `Cargo.lock`). Native builds typically need more than a minimal C toolchain.

Compared to the root **`Dockerfile`** (Ubuntu, `build-essential`, `cmake`, `clang`, and so on), a FIPS build stage will often require additional packages—for example **ninja**, **perl**, **Go** (aws-lc’s CMake build), and possibly others as required by the pinned **aws-lc** / **aws-lc-rs** release. Follow the build prerequisites for the versions in your lockfile. The project’s **`Dockerfile`** installs **`ninja-build`**, **`perl`**, and **`golang-go`** in the builder stage for this reason.

Practical patterns:

- **`Dockerfile.fips`** or a dedicated **BuildKit target** so the default image stays unchanged.
- **Build args** such as `cargo build --release -p pgdog --features fips` (and a decision on whether plugins are built with the same feature set). This repository’s **`Dockerfile`** uses **`ARG PGDOG_FEATURES`** (pass **`--build-arg PGDOG_FEATURES=fips`** to `docker build`; the default image leaves it empty).

### 6. OS-level “FIPS mode” vs library FIPS

These are **different** controls:

- **Rustls `fips` feature + FIPS `CryptoProvider`:** uses the FIPS-validated module path documented for rustls/AWS-LC.
- **Container/host FIPS mode** (for example certain RHEL/UBI images or kernel-level FIPS): an operational choice some organizations require **in addition** to library configuration.

Document which combination you support for published **`-fips`** images.

---

## Docker image publishing

Extend **`.github/workflows/package.yml`** (or add a sibling workflow):

1. **Build** the image with a build-arg (or dedicated Dockerfile) that runs **`cargo build --release`** with **`--features fips`** for the `pgdog` binary.
2. **Tag** clearly, for example `:main-fips`, `:<version>-fips`, and optionally a `:fips` moving tag—parallel to existing semver and SHA tags.
3. **Attestations:** reuse the same provenance/attestation pattern as the non-FIPS image where applicable.
4. **CI:** add a job (or matrix leg) that compiles **`cargo build -p pgdog --features fips`** so the FIPS configuration does not rot; FIPS builds are slower—running on `main`, releases, or nightly is reasonable.

---

## Summary table

| Layer | Action |
|--------|--------|
| **tokio-rustls** | Enable **`fips`** → **`rustls/fips`** |
| **Application** | Early **`default_fips_provider().install_default()`**; optional **`config.fips()`** checks |
| **Custom TLS** | Narrow or gate custom verifiers for FIPS algorithm policy |
| **Docker / CI** | **`--features fips`**, extra native build deps, distinct **`-fips`** tags |
| **Documentation** | State clearly that **TLS** is what the **`fips`** feature targets; **PostgreSQL auth / legacy digests** may still use non-FIPS algorithms unless separately addressed |

---

## References

- [tokio-rustls (GitHub)](https://github.com/rustls/tokio-rustls)
- [rustls: Using rustls with FIPS-approved cryptography](https://docs.rs/rustls/latest/rustls/manual/fips/index.html)
