# Changelog

## 0.1.0

- Initial Pi package scaffold.
- Added sample `hello` extension.
- Added `scaffold-notes` maintenance skill.

## [Unreleased]

### hush (bws-tui 0.1.0)

Breaking release. `hush` is now a client of a root broker daemon, and the client no longer has a command that fetches a vault value to stdout. Vault commands and the TUI need the daemon, while `hush install` and `hush status` work without it. Machines on `bws-tui` 0.0.4 must install the daemon (`hush install`) after upgrading.

- Added a root broker daemon (`hush daemon`) that owns the access token, the metadata catalog, the audit log, and every secret value. The client talks to it over a local socket checked with peer credentials (#75).
- Added `hush run --secret KEY -- <command>`, which starts the command from the daemon with the values in its environment. Output masking is best effort. It replaces exact values of 8 bytes or more, and a shorter value gets a warning and is not masked. `hush exec --key` is an alias on the same path (#78).
- Moved reveal, copy, edit, and delete into the broker. Each needs a fresh password check on the caller's terminal. Reveal shows the value on the terminal, never on stdout (#84).
- Creates and value edits now go through the official Bitwarden Rust SDK (`bitwarden` 2.1.0) inside the daemon, so secret values never appear in any process argv. `bws` 2.1.0 still takes values only in argv (bitwarden/sdk-sm#1568). Reads, the catalog, and id-only deletes stay on `bws` (#84, #128).
- Added `hush install` and `hush status` for a systemd service on Linux and a LaunchDaemon on macOS, with the token stored root-only (#90).
- Removed `hush get`, `hush sync`, the `--value` flags, the user metadata cache, and the client audit log. A missing daemon is a hard error for every vault command and the TUI (#84).
- The broker talks to the Bitwarden US cloud only. SDK writes always use the US cloud. `bws` runs with a cleared environment but still reads root's `bws` config file, so that profile must also stay on the US cloud. Custom server URLs (EU cloud, self-hosted) are not supported in this release.

### Added

- agent-native hush: exec env injection, scoped get, list --json, audit log (#54) [#54]
- secrets, without the ceremony (#40) [#40]
- global, guided, and worktree-safe (#41) [#41]
- add pr-review-queue fleet reviewer skill (#35) [#35]
- add public Herdr fleet workflow (#32) [#32]
- add plugin packaging and question TUI (#26) [#26]
- share documentation workflows (#30) [#30]
- add skill-inspector plugin + verdict-aware renderer
- Add skill-inspector skill: skillspector wrapper with readable reports (#28) [#28]
- add ship-issue Claude Code plugin (#27) [#27]
- append output and dedupe events (#24) [#24]
- run matching bash hooks (#23) [#23]
- add config status command (#22) [#22]
- port dogfood skill to Claude Code plugin (#14) [#14]
- package shared Pi skills, extensions, and 9 Claude Code plugins (#11) [#11]
- Add public shared skill/plugin ports (#4) [#4]
- add Bambu Lab 3D-printing plugin and skill
- add slash argument completions
- add YouTube analyzer plugin marketplace
- report slice completion status
- add grill-first AFK workflow

### Changed

- bump brace-expansion from 5.0.5 to 5.0.7 in the npm_and_yarn group across 1 directory (#37) [#37]
- bump ws from 8.20.0 to 8.21.1 in the npm_and_yarn group across 1 directory (#31) [#31]
- bump undici in the npm_and_yarn group across 1 directory (#29) [#29]
- bump shell-quote (#16) [#16]
- bump the npm_and_yarn group across 2 directories with 1 update (#12) [#12]
- Port claude-md-improver skill to Claude Code plugin (#13) [#13]
- Package shared Pi skills and extensions (#7) [#7]
- bump the npm_and_yarn group across 1 directory with 2 updates (#9) [#9]
- bump the npm_and_yarn group across 1 directory with 2 updates (#5) [#5]
- Initial commit

### Fixed

- hush: TUI now reports a clear "no TTY" error with subcommand guidance instead of crossterm's cryptic "Device not configured" failure (#57)
- dependencies: refresh ip-address, brace-expansion, protobufjs, and the docs starter security lockfiles; retain protobufjs 7.x compatibility (#56)
- remediate merged-#35 CodeRabbit findings (#36) [#35]
- post-merge remediation for #33 (validator hardening, packaging hygiene, ask-codex metadata) (#34) [#33]
- complete issue #10 port hardening (#33) [#10]

### Security

- bump protobufjs to 7.5.6 (#6) [#6]

