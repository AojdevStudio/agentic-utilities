# Updating Hush

Run `hush update` from the system installation on Apple silicon or x86_64 GNU/Linux. It uses the OS copy of curl. The command may ask for sudo to change a root-owned program. Secret operations do not ask for a password. Check that your shell forwards commands to `/usr/local/bin/hush`. A Cargo copy earlier in PATH can hide the system installation.

The updater needs a healthy, matching daemon. It checks the latest stable release, refuses to interrupt an active operation, installs the verified image and restarts the service. New requests receive a retry message during the swap. The service rebuilds its catalog, so allow time for the provider to answer. If startup fails, Hush restores the previous binary and checks the service again. A provider outage can prevent both versions from starting. Check `hush status` and the service logs if recovery fails.

A daemon older than 0.2.0 refuses the `macos_share_permissions` key and does not start. Remove the key from `/etc/hush/hushd.toml` before you go back to one.

The updater handles only `/usr/local/bin/hush`. For a service that runs another path, use the bootstrap steps below with the path in its service definition.

## Maintenance for permanent runs

If the broker is busy, the updater stops before changing anything. It lists the program names and PIDs of direct children it can still see. It never reads their arguments or environment. Names may be truncated. A short operation can end before the list is collected.

For a permanent run such as a tunnel, arrange an independent way to reach the machine and a maintenance window. Move traffic first. Stop the jobs that launch those runs so they cannot respawn, wait for their children to finish, then run `hush update`. Verify the managed daemon with `hush status` before restarting those jobs. Check each service and its downstream connections before restoring traffic. If the installed release predates the updater, follow the bootstrap procedure below during the same window.

## First upgrade from 0.1.0

That release has no updater or version handshake. Bootstrap once from a trusted administrator session. Verify the release manifest with an independently authenticated copy of the release public key and check the matching binary digest **before** staging it. Use a root-owned directory and reject writable ancestors and symlinks. Keep a protected copy of the old image.

1. Stop callers, drain all runs, and check the service manager's main PID and its children. A restart interrupts broker traffic and can end those children.
2. Stop the job with `sudo launchctl bootout system/hush` or `sudo systemctl stop hush.service`. Verify the old process has exited. The old Mac daemon has no socket owner record. After it exits, verify that no process holds the socket and that the path is a root-owned socket in the protected broker directory. Manually remove the stale `/var/run/hush/hush.sock` if present, before moving the binary. A connection refusal alone does not establish that removal is safe.
3. Atomically rename the verified root-owned 0755 image into place on the same filesystem. Run `sudo launchctl bootstrap system /Library/LaunchDaemons/hush.plist` or `sudo systemctl start hush.service`.
4. Verify the client and daemon versions and the binary match in `hush status`. If the daemon fails, stop it, restore the backup, start it and verify reachability before resuming callers. Older daemons report an unknown version.

`hush install` leaves an already running service alone. Replacing the executable by hand leaves that service on old code.

## Trust model

The OS, administrator, local service manager and publisher's Ed25519 key and its signing environment are trusted. Local users, environment variables, the network, redirects, release storage and downloaded bytes are untrusted. A compromised signer or root account is outside this model. An attacker can block delivery or replay the current release to hide a newer one. The installed stable version is the downgrade floor.

* The client elevates only the fixed system path. Root checks the executable and its ancestry with the installer's descriptor walk, including ownership, permissions, ACLs and hard links. No alternate URL, trust key, path or force flag is accepted.
* The downloader clears the environment, disables curl configuration, restricts transport and redirects to HTTPS, and bounds time and bytes. It authenticates the exact manifest before parsing. The binary embeds the 32 raw public key bytes from `update.pub`. Only a stable release for this platform with a higher semantic version can be installed. Asset names are fixed. SHA-256 covers the complete executable. No archive extraction or downloaded executable probe occurs.
* An exclusive activity lock spans the last health check, exchange, restart and recovery. Each operation takes a shared lock before work, including through child cleanup. The health query checks kernel peer credentials against the manager PID, the daemon image's device and inode, the activity lock identity and the expected version. It reads no secrets.
* A separate socket lease records the socket identity. After a crash a new owner may reclaim its recorded refused socket. A busy unrecognized Mac socket stays in place.
* The verified image goes to an exclusively created sibling, then an atomic exchange preserves the previous inode. A failed recovery, power loss or forced termination may leave `.hush-update` beside the binary. Never run it blindly. Stop callers, authenticate both images against their signed manifests and follow the bootstrap procedure to restore the chosen release. Remove the leftover only after recovery.

## Release checklist

1. Increment the package and lockfile version for every release. Never reuse a version. Build with `cargo build --release --locked` on each target. Use the tag format `bws-tui-v<VERSION>`.
2. On macOS use a Developer ID Application certificate for the same team, a fixed identifier and a secure timestamp. Inspect the timestamp, team and designated requirement for every image. Test two different signed builds on the same protected folder and LAN destination before claiming permission continuity.

   ```sh
   codesign --force --timestamp --options runtime --identifier hush --sign "$identity" "$asset"
   codesign --verify --strict --verbose=2 "$asset"
   codesign -dvv -r- "$asset" 2>&1
   ```

3. Name each image `hush-<target>` using `aarch64-apple-darwin` or `x86_64-unknown-linux-gnu`. After all signing and packaging, write a UTF-8 JSON object with exactly four strings, `version`, `target`, `sha256` (lowercase hex of the final bytes) and single-line `notes`. Sign the exact JSON as raw Ed25519. Use a trusted signing host with an existing broker, a restricted publisher project and OpenSSL 3. Set `project` and `asset` to the project name and image path. Use Bash to copy the inherited descriptor into a pipe owned by the publisher. Opening the original root-owned pipe by path can fail on Linux. The key stays out of arguments, environment variables and regular files. Keep the signing broker and its machine account out of distribution.

   ```sh
   hush run -n --project "$project" --fd HUSH_RELEASE_SIGNING_KEY -- /bin/bash -o pipefail -c '
     cat <&"$HUSH_RELEASE_SIGNING_KEY_FD" | openssl pkeyutl -sign -rawin -inkey /dev/stdin \
       -in "$1.json" -out "$1.json.sig"
   ' bash "$asset"
   ```

4. Independently verify both signatures and hashes. Retain the previous release for recovery. After approval, attach each image, its appended `.json` and `.json.sig` files to the repository's latest stable GitHub release. Reserve the repository’s latest stable release for Hush. A release for another component must leave this latest designation unchanged or include the same six authenticated assets. Missing assets fail closed. Rotation requires a trusted transition release or a fresh authenticated bootstrap.

## Renewing Developer ID

Renew the Developer ID Application certificate before it expires. Keep the same team and identifier. Compare the old and new [designated requirements](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements) and repeat the permission tests. Check for the Apple anchor, Developer ID certificate type and team, with no leaf fingerprint pin. Increment the release version, hash the newly signed executable and sign a fresh manifest. Hush verifies Ed25519 and the file digest independently of the Apple certificate. Renewing Developer ID does not rotate the update key.

[Apple's Developer ID guidance](https://developer.apple.com/support/developer-id/) and [TN2206](https://developer.apple.com/library/archive/technotes/tn2206/_index.html) explain why expiry alone does not prevent downloading and running an existing CLI signed and securely timestamped while the certificate was valid. Revocation, Gatekeeper and notarization policy still apply. Verify distribution policy separately before publishing.
