//! The signature is over the exact manifest bytes. No remote file names,
//! shell arguments, paths, or executable probes enter the install decision.
use super::{custody::Dir, native_host};
use anyhow::{ensure, Result};
use ring::{digest, signature};
use semver::Version;
use serde::Deserialize;
use std::{io::Read, process::Stdio};

const BASE: &str = "https://github.com/AojdevStudio/agentic-utilities/releases/latest/download";
const KEY: &[u8; 32] = include_bytes!("../../update.pub");
const MAX_BINARY: usize = 64 * 1024 * 1024;
const TARGET: &str = if cfg!(all(target_os = "macos", target_arch = "aarch64")) {
    "aarch64-apple-darwin"
} else if cfg!(all(
    target_os = "linux",
    target_arch = "x86_64",
    target_env = "gnu"
)) {
    "x86_64-unknown-linux-gnu"
} else {
    ""
};

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Manifest {
    version: String,
    target: String,
    sha256: String,
    notes: String,
}

pub(super) struct Release {
    pub version: Version,
    pub notes: String,
    pub bytes: Vec<u8>,
}

fn fetch(root: &Dir, name: &str, limit: usize) -> Result<Vec<u8>> {
    let mut child = native_host::curl(root)?
        .env_clear()
        .current_dir("/")
        .args([
            "-q",
            "--fail",
            "--silent",
            "--location",
            "--max-redirs",
            "5",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--max-time",
            "120",
            "--max-filesize",
            &limit.to_string(),
            "--url",
            &format!("{BASE}/{name}"),
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut bytes = Vec::new();
    let read = child
        .stdout
        .take()
        .unwrap()
        .take(limit as u64 + 1)
        .read_to_end(&mut bytes);
    let status = child.wait()?;
    read?;
    ensure!(
        status.success() && !bytes.is_empty() && bytes.len() <= limit,
        "cannot download {name} within release limits"
    );
    Ok(bytes)
}

fn verify(bytes: &[u8], sig: &[u8], key: &[u8], current: &Version) -> Result<(Manifest, Version)> {
    signature::UnparsedPublicKey::new(&signature::ED25519, key)
        .verify(bytes, sig)
        .map_err(|_| anyhow::anyhow!("invalid Hush release signature"))?;
    let manifest: Manifest = serde_json::from_slice(bytes)?;
    ensure!(
        manifest.target == TARGET && !TARGET.is_empty(),
        "wrong release platform"
    );
    let version = Version::parse(&manifest.version)?;
    ensure!(
        version.pre.is_empty() && version.build.is_empty(),
        "expected a stable release"
    );
    ensure!(
        &version >= current,
        "refusing downgrade from {current} to {version}"
    );
    ensure!(
        !manifest.notes.trim().is_empty() && !manifest.notes.chars().any(char::is_control),
        "invalid release notes"
    );
    Ok((manifest, version))
}

pub(super) fn download(root: &Dir, current: &Version) -> Result<Option<Release>> {
    ensure!(!TARGET.is_empty(), "unsupported update platform");
    let name = format!("hush-{TARGET}");
    let bytes = fetch(root, &format!("{name}.json"), 16384)?;
    let sig = fetch(root, &format!("{name}.json.sig"), 64)?;
    let (manifest, version) = verify(&bytes, &sig, KEY, current)?;
    if version == *current {
        return Ok(None);
    }
    let bytes = fetch(root, &name, MAX_BINARY)?;
    let hash = digest::digest(&digest::SHA256, &bytes);
    let hex: String = hash.as_ref().iter().map(|b| format!("{b:02x}")).collect();
    ensure!(
        manifest.sha256 == hex,
        "Hush download failed SHA-256 verification"
    );
    Ok(Some(Release {
        version,
        notes: manifest.notes,
        bytes,
    }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::{Ed25519KeyPair, KeyPair};

    #[test]
    fn only_signed_stable_releases_for_this_platform_at_or_above_current_are_eligible() {
        if TARGET.is_empty() {
            return;
        }
        let pair = Ed25519KeyPair::generate_pkcs8(&ring::rand::SystemRandom::new()).unwrap();
        let pair = Ed25519KeyPair::from_pkcs8(pair.as_ref()).unwrap();
        let current = Version::new(1, 9, 3);
        for (version, target, allowed) in [
            ("1.9.2", TARGET, false),
            ("1.9.3", TARGET, true),
            ("1.10.0", TARGET, true),
            ("2.0.0-beta", TARGET, false),
            ("2.0.0+local", TARGET, false),
            ("2.0.0", "foreign", false),
        ] {
            let mut body = serde_json::to_vec(
                &serde_json::json!({"version":version,"target":target,"notes":"Fix","sha256":"00"}),
            )
            .unwrap();
            let sig = pair.sign(&body);
            let check =
                |bytes: &[u8]| verify(bytes, sig.as_ref(), pair.public_key().as_ref(), &current);
            assert_eq!(check(&body).is_ok(), allowed, "{version} {target}");
            body.push(b' ');
            assert!(check(&body).is_err());
        }
    }
}
