# 0002. Hush broker: agents use secrets without seeing them

Status: accepted (2026-10-13). Built as four stacked PRs.

## Problem

Agents run as the same OS user as the human. Today `BWS_ACCESS_TOKEN` and about 63 real values sit in `~/.env`, every shell, and every service. So any agent can run `env`, `cat ~/.env`, `bws secret list`, `hush get`, or `hush exec -- sh -c 'echo $X'` and see values. A friendlier CLI cannot fix that, because the agent can go around it.

Goal: any agent (any harness, or a plain script) can use a secret but never sees its value. The model is 1Password: the CLI holds no key, and `run` puts values into a child process and masks them in the output.

Accepted limit: a command that deliberately prints its own secret in a transformed form (for example base64) can leak that one value. Masking is best effort.

## Decision

Sol's broker design is the base. Wonder Full's child-run design replaces Sol's spawn step. Signed command grants from Wonder Full are not part of this decision.

### Process split

- `hush daemon` (a hidden subcommand of the same binary) is the broker. It runs as root. It is the only process that holds the BWS token or any secret value.
- `hush` is the client. It holds no token and never receives secret bytes for `run`.
- They talk over one local Unix socket. No TCP. The daemon reads the caller's uid, gid, and pid from the kernel (`SO_PEERCRED` on Linux, `getpeereid` and `LOCAL_PEERPID` on macOS). Policy uses those values, never a value the client claims.
- Socket paths: `/run/hush/hush.sock` (Linux), `/var/run/hush/hush.sock` (macOS). Debug builds honor `HUSH_SOCKET` for tests and same-user development. Release builds ignore it, and a release client passes its terminal or stdin only to a daemon running as root.

### Local-user trust

The broker trusts every local non-root account to request any vault secret for a run. Kernel peer credentials identify the caller and select the run identity. They do not restrict which secrets that caller may use. Caller allowlisting is tracked separately in [#76](https://github.com/AojdevStudio/agentic-utilities/issues/76).

### Token custody

- Linux: root systemd service. Token is a systemd credential (`LoadCredentialEncrypted=` where systemd is 250 or newer, otherwise a root-only `LoadCredential=` file).
- macOS: root LaunchDaemon. Token is a root-only file `/var/db/hush/token`, mode 0600, directory 0700. (Sol proposed a System Keychain item. A root-only file gives the same protection against a non-root agent and does not need a signed binary. Keychain can come later.)
- The daemon refuses to start if the token file is not owned by root with mode 0600. On Linux it also accepts mode 0400, the read-only mode systemd gives a runtime credential. Stored Linux credential sources stay 0600. Special mode bits are always refused.
- The daemon runs `bws` by absolute path with a cleared environment plus `BWS_ACCESS_TOKEN`. The `bws` child runs as root, so non-root processes cannot read its environment. They can still read its argv on Linux unless `/proc` is mounted with `hidepid`, so `bws` gets only ids and metadata in argv. Values are written through the Bitwarden SDK instead (see PR 3 decisions).

### Client surface

The client is one small type. No public type contains a secret value.

```rust
pub struct Client { /* private transport */ }

impl Client {
    pub fn connect() -> Result<Self>;
    pub fn catalog(&mut self, project: Option<&str>) -> Result<Vec<SecretMeta>>;
    pub fn run(&mut self, spec: RunSpec, sink: &mut dyn OutputSink) -> Result<RunOutcome>;
    pub fn reveal_to_tty(&mut self, secret: SecretRef, tty: BorrowedFd<'_>) -> Result<()>;
}
```

CLI usage:

```bash
hush list [--json]                                   # metadata only
hush run --secret CLOUDFLARE_API_TOKEN -- wrangler deploy
hush run --secret "<KEY_NAME>=<ENV_NAME>" --fd <OTHER_KEY> -- ./deploy.sh
hush reveal --key CLOUDFLARE_API_TOKEN               # human only, real TTY, approval
```

`hush get` is removed. `hush exec` stays one release as an alias of `hush run` with the same code path.

### Child run (from Wonder Full)

The daemon starts the child. It never uses process replacement, and it never runs the child as root.

1. Resolve each `--secret` / `--fd` reference to one secret id through the daemon's catalog. Audit before any fetch.
2. Fetch each value inside the daemon.
3. Pick the run identity:
   - `RunAs::Requester` (default): the caller's own uid and gid, from the socket. The child can use the caller's files.
   - `RunAs::HushRun`: a dedicated `hushrun` system user. The daemon policy file (`/etc/hush/hushd.toml`) can require this for named high-value keys. Then a sibling process of the agent cannot read the child's environment.
   - Root is never a run identity. A request that resolves to uid 0 is refused.
4. Build the child environment from scratch: the bindings, plus a short allowlist copied from the client request (`PATH`, `HOME`, `USER`, `LOGNAME`, `LANG`, `LC_*`, `TERM`, `TZ`, `TMPDIR`). Strip anything named `BWS_*`, `LD_*`, or `DYLD_*`.
5. Delivery per binding:
   - `--secret NAME[=ENV]`: the value goes in the child's environment.
   - `--fd NAME[=ENV]`: the value goes through a pipe. The child gets `ENV_FD=<n>` and reads the value from that fd. For hush-aware tools, this keeps the value out of `/proc/<pid>/environ`.
6. Drop to the run identity with `setgroups`, `setgid`, then `setuid` before exec. Close every inherited fd except stdin, stdout, stderr, and the delivery pipes. Set the working directory from the client request and refuse if it does not exist.
7. Capture stdout and stderr through pipes. Forward stdin and signals (INT, TERM, HUP, QUIT) from the client. Mask both streams. Send masked frames and the exit status back.
8. Zero every secret buffer when the child exits. If the client disconnects, kill the child's process group.

### Masking (Sol)

A streaming byte masker per stream. It holds back `longest_secret_len - 1` bytes between chunks, so a value split across two reads is still caught. It replaces exact secret byte sequences with `<hidden by hush>`. Values shorter than 8 bytes are not masked, and `hush run` warns once on stderr naming the key. No encoded variants in this decision.

### Types

```rust
struct SecretMaterial(secrecy::SecretBox<[u8]>); // daemon only. No Clone, Debug, Serialize, or public constructor.
trait VaultBackend { fn catalog(&self) -> Result<Vec<SecretMeta>>; fn fetch(&self, r: &SecretRef) -> Result<SecretMaterial>; }
enum RunAs { Requester, HushRun }
enum Delivery { Env, Fd }
struct Binding { secret: SecretRef, env: EnvName, delivery: Delivery }
struct RunSpec { bindings: Vec<Binding>, program: OsString, args: Vec<OsString>, cwd: PathBuf, env_passthrough: Vec<(EnvName, OsString)> }
```

`SecretMaterial` lives only in daemon modules. The wire protocol module is private, and no frame type can hold `SecretMaterial` (it does not implement `Serialize`). A test proves this.

### Human reveal

`hush reveal` requires a real terminal. The client passes its TTY fd to the daemon over the socket (`SCM_RIGHTS`). The daemon asks the human to approve on that TTY, then writes the value straight to it. The value never crosses the socket as a frame and never reaches the client's stdout. A pipe such as `hush reveal ... | cat` is refused.

Approval checks the account password of the socket's peer uid: PAM on Linux, OpenDirectory on macOS. Agents do not know the password. Touch ID can replace this later. Edit, delete, and TUI copy go through the same approval.

Remembered approval (decided 2026-12-23): after the password is typed for a reveal or copy, the daemon lets the same running program reveal and copy for 15 minutes without asking. The prompt says so before the password is typed. The program is the peer process, named by uid, process id, and start time read when it connects. Every check of the terminal and the foreground stays. Use does not extend the time, and time asleep counts. Edit and delete always ask. A request that is cancelled before the password is accepted remembers nothing. Binding to the terminal window was rejected: a background job can take the foreground, and `tmux` can run a new command in the window. What stays open: a program that can type into the terminal can press keys in a TUI that is still unlocked.

Add policy (decided 2026-10-14): daemon-backed add does not require password approval. Add must fail if the key already exists in the resolved project. Overwriting a value counts as an edit, and an edit needs approval.

### Ownership

- The daemon owns the token, the catalog, the audit log, and every secret value. It also owns every helper child it starts, value-input readers and `bws` calls, each in a fixed table it alone reaps.
- The client owns the terminal, stdin and stdout forwarding, and TUI state.
- BWS owns stored values. The kernel owns peer identity.

## Build plan: four stacked PRs

1. `hush-broker/1-core`: this ADR, the private wire protocol, `hush daemon` socket server with peer credentials, `VaultBackend` with a fake backend and the real `bws` backend, the daemon-owned metadata catalog, `Client::catalog`, and `hush list` through the broker when a daemon is reachable. Existing commands keep working.
2. `hush-broker/2-run`: daemon-owned `run` with the child-run steps above, the streaming masker, `hush run`, and `exec` as an alias.
3. `hush-broker/3-human`: `hush reveal` with TTY fd passing and password approval, approval for edit, delete, and copy, a metadata-first TUI, and removal of `get`, the old `exec` code, value-bearing public structs, and the user-owned cache.
4. `hush-broker/4-install`: `hush install` and `hush status` for Linux (systemd unit, credential, `hushrun` user, socket dir) and macOS (LaunchDaemon, token file, `hushrun` user), plus docs. Installing on a machine stays a human step with `sudo`.

Outside this stack: EnvSync stops writing secret values, shells stop sourcing them, services move to `hush run`, and each machine gets the daemon. Those changes live in other repos and on the machines.

## PR 3 decisions

These record how `hush-broker/3-human` implements the human surface. They refine the sections above.

- **Typed operations.** One private enum carries `Add`, `Reveal`, `Copy`, `Edit`, and `Delete` beside the unchanged run frames. Replies carry metadata or a typed refusal. No frame type can hold a value or a password. One exhaustive match names each operation's descriptor roles. The daemon handler's match sends reveal, copy, edit, and delete through approval and add around it. The client calls `Client::operate(op, fds)` and `Client::projects()`, which replace the sketched `reveal_to_tty`.
- **Descriptor framing.** Descriptors travel with `SCM_RIGHTS` on the first byte of a request frame only. macOS installs every passed descriptor before it copies the control data, then cuts that data without lowering its length. So the receive buffer holds more rights than Linux or macOS sends in one message, and parsing reads only the control bytes the kernel returned. Every received descriptor is owned before any check. Missing descriptors, extra descriptors, more than any operation takes, late rights, and foreign control data are refused, and every received descriptor is closed. Truncated control data drops the connection. Linux receives descriptors close-on-exec in the same call. macOS has no such flag and marks them one call later, so on macOS `bws` starts with `POSIX_SPAWN_CLOEXEC_DEFAULT` and the kernel closes every descriptor the spawn does not name. Run children close every inherited descriptor themselves. No received descriptor reaches a run or `bws` child.
- **Terminal checks.** The daemon requires a read-write terminal owned by the peer uid. It must be the peer's controlling terminal, and the peer must be in its foreground process group. A process cannot query those facts on a terminal that is not its own, so the daemon reads them from the kernel's record of the peer process (`/proc/<pid>/stat` on Linux, `proc_pidinfo` on macOS). A passed descriptor shares its open file description, and with it `O_NONBLOCK`, with the client and every copy, so the daemon never uses it for I/O. It opens the same terminal itself (`/proc/self/fd/N` on Linux, the `ttyname_r` path with `O_NOFOLLOW` on macOS), non-blocking, close-on-exec, and without acquiring it as a controlling terminal. It keeps the received descriptor open until the new one shows the same file type, device, inode, device number, and owner, and passes the same peer checks. Any failure refuses. There is no fallback to the passed descriptor. The daemon checks the peer again before every prompt and disclosure. The client passes the real terminal device behind stdin, stdout, or stderr, because a `/dev/tty` descriptor reports the `/dev/tty` node, not the user's own terminal. `hush reveal` refuses redirected stdout before connecting.
- **Approval.** Reveal, copy, edit, and delete each need a password check. The password is never cached. Since 2026-12-23, reveal and copy may use a remembered approval, described above. The password prompt runs on the passed terminal with echo, line editing, and signals off. Typeahead is flushed first, and the terminal mode is restored on every path. Ctrl-C, a closed terminal, a client disconnect, or a timeout cancels it. Each human request gets one 120 second deadline at handler entry. Prompts, lookups, provider waits, and lock waits all use what is left of it, and none starts a fresh one. Any activity on the client socket during a human request cancels it for good. The daemon checks before every read or write attempt and again after it, so ready input, end of file, or a fast reply cannot skip a cancellation. The daemon never reads a passed value input or changes its flags. A forked child reads it and forwards at most 64 KiB plus one byte through a pipe the daemon created and holds alone. The daemon accepts the bytes only after end of file, a clean child exit, and a fresh check. After `fork` the child runs only raw async-signal-safe calls on memory prepared before the fork. It resets signal handlers while every signal is blocked, sets a parent-death signal on Linux and an alarm on both systems, closes every descriptor but its two up to a fixed ceiling, and wipes its buffer before it exits. The ceiling is the hard descriptor limit, fixed at daemon start before the token loads or any thread starts, and on macOS lowered from unlimited to the kernel's per-process maximum. The daemon never raises it. Value-input readers and `bws` calls each take a slot in a fixed table of 32 before they start. A slot frees only when the table reaps the child. A killed child that does not exit keeps its slot, and a full table refuses at once. Stopping a request uses one 250 ms cleanup budget to restore the terminal mode, clear a revealed value, and reap stopped children. A failed clear is reported, never assumed, and a mode that could not be restored stops any write. The password stays in a bounded zeroizing buffer. PAM and OpenDirectory calls cannot be interrupted, so the daemon checks the request before and after them. The whole handler therefore has no hard time bound while one of them runs. Linux uses PAM service `hush` with `pam_authenticate` then `pam_acct_mgmt`, and a missing service file is refused before any prompt. macOS uses OpenDirectory. Installing the PAM service file is PR 4 work.
- **Writes.** One daemon mutation lock covers the fresh duplicate lookup and the single create, and also rename collisions on edit. It is never held while a human types. A request waiting for it stops as soon as its client leaves or its deadline passes. The SDK checks the request after login and again immediately before the first mutation call, and a `bws` delete checks immediately before the spawn. A request stopped before that point is cancelled and wrote nothing. Once the write may have started, a cancel, a timeout, or an unclear failure is uncertain. Creates and value edits go through the Bitwarden SDK at the version the iOS bridge already pins. Reads, the catalog, and id-only deletes stay on `bws`. A write whose outcome is unknown is reported as uncertain and is never retried. That includes a `bws` delete that started and then failed or timed out. The SDK trims keys and copies a field it refuses into its error and debug log. So the daemon applies the SDK's limits first, counted in characters. A key has 1 to 500 that `trim` leaves unchanged. A note has at most 7000 and is empty or not only whitespace. A value is UTF-8 with 1 to 25000 and at most 64 KiB. Proposed keys and notes are checked before any lookup, audit line, or prompt. New values are checked as soon as they are read. Kept keys, notes, and values are checked again before any SDK login. A writer outside this daemon can still create a duplicate key at the same moment, and the daemon does not delete anything to undo that.
- **Audit.** The daemon writes a human audit line after resolution and before approval, disclosure, or any write. Each line records an attempt, not a completed operation.
- **Copy.** After approval, the daemon writes a bounded OSC 52 sequence to the passed terminal and replies that the copy was sent. Terminals cannot confirm delivery, so `hush` promises no delivery and no clearing. This replaces the earlier native clipboard copy.
- **Reveal.** The daemon shows the value on the terminal's alternate screen until Enter, then clears it. Control characters in stored values are escaped so a value cannot drive the terminal.
- **Removals.** The client loses `bws` access, `hush get`, `hush sync`, the user metadata cache code, the old `exec` module, value-bearing structs, its own audit log, and clipboard handling. A missing daemon is a hard error for every command. Existing cache and audit files on disk are left alone.

## Alternatives considered

- Opus: a separate-user daemon that hands values to the client, which then starts the command. It lost because the agent's own process received raw values.
- Wonder Full in full: every command needs a human-signed grant. It lost because unattended agents would need a human for each new command.
- Harness sandbox features: not agent-agnostic.

## Open questions

- A root LaunchDaemon on macOS conflicts with the rule that Mac background jobs ship through `obi bgjob deploy`. PR 4 documents it as an exception unless `obi bgjob` grows LaunchDaemon support. [bws-tui/docs/install.md](../../bws-tui/docs/install.md) documents the exception for operators.
- PAM headers (`libpam0g-dev`) must exist on the Linux build machine and CI runner for PR 3.
