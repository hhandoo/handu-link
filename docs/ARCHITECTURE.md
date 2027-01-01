# Architecture

## Layers

```
lib/
  app/        startup, dependency wiring (providers.dart), router, theme
  core/       errors, logging, redaction, platform helpers
  domain/     entities, repository interfaces, pure services (parsers, key codec)
  data/       Drift database, migrations, repositories, secure storage
  features/   one folder per feature: logic at the top, widgets in ui/
  shared/     app shell, dialogs, common widgets
```

Dependencies point inwards: `features` and `data` use `domain`; `domain` knows
nothing about Flutter widgets, SQLite or SSH sessions. Widgets never call
dartssh2; they go through the services below.

Everything is injected with Riverpod. `app/bootstrap.dart` opens the database,
credential store and settings, then passes them to the widget tree as provider
overrides. Tests do the same with an in-memory database and secret store
(`test/support/test_env.dart`), so they run the production code.

## SSH

| Class | Role |
| --- | --- |
| `ConnectionSettingsResolver` | Pure: turns a saved connection into the one that is used, by applying its groups' settings to the fields it inherits. Nearest group wins, then the app defaults; a deleted reference reads as "not set" and never falls through; login and jump come whole from one place; variables merge, the connection's own winning. SFTP records are never resolved against groups |
| `SshTargetResolver` | The only place that turns saved records into `SshTarget`s: runs the resolver, then resolves jump hosts, proxies, certificates and the agent key per hop |
| `SshTarget` | A resolved, immutable description of what to connect to, including jump hosts, and per hop the proxy, agent forwarding, environment variables and agent key. `routeFingerprint` covers all of them; `withoutSessionOptions()` drops forwarding and variables |
| `ProxyConnector` | Opens the first hop's TCP connection through a SOCKS5 (no auth or username/password, remote name lookup) or HTTP CONNECT (basic auth) proxy and hands dartssh2 a socket. A proxy that fails is an error: there is no direct fallback (`UnavailableProxyConnector` refuses outright) |
| `SshConnector` | TCP (or the proxy), host-key check, authentication (keys, certificates, the agent, FIDO2 keys through the agent with a 60-second touch wait), jump hosts, agent forwarding and environment variables on the final hop, history |
| `ForwardedAgentHandler` | Answers a server's forwarded agent requests: lists keys and signs, nothing else. In Ask mode each key is confirmed once or for the connection; every signature is reported to Activity by fingerprint |
| `SshAgentClient` | Talks to the local agent (`SSH_AUTH_SOCK`, or the Windows OpenSSH named pipe), including certificates and `rsa-sha2-*` signatures |
| `SessionSetupNotice` | What a server refused while a terminal was set up (a variable outside AcceptEnv, forwarding, PTY), shown as a banner; the session carries on |
| `HostKeyVerifier` | Applies the host-key policy and asks the user |
| `SshInteraction` | The questions the SSH layer may ask; dialogs in the app, scripted answers in tests |
| `SshConnection` | One live connection, reference counted with `retain()` / `release()` |
| `ConnectionManager` | Registry of live connections. Reuses one only when `routeFingerprint` matches; a connection with agent forwarding is never shared, and `shared()` connects SFTP, forwards and the app's own commands without forwarding or variables |
| `TerminalSession` | One terminal and its buffer; lives outside the widget tree. Keeps the screen, clipboard rules, sticky keys, reconnecting and status |
| `TerminalBackend` | What a terminal talks to, one per connection attempt: `SshShellBackend`, `TelnetBackend` (`TelnetCodec` over a `DirectTelnetRoute` socket or an `SshTelnetRoute` direct-tcpip channel) and `SerialBackend` (a `SerialDriver`: termios through `dart:ffi` on Linux and macOS, Win32 on Windows, none on Android). `EndpointBackends` makes the Telnet and serial ones from saved endpoints |
| `SessionOrigin` | Where a session goes (`SshOrigin`, `EndpointOrigin`): its label, status-bar text, how it splits and how the layout saves it |
| `CommandCapture` | Reads the command line typed at a shell prompt back from the screen (OSC 133 marks when the shell sends them). Records nothing unless a feature listens, and never a password, a full-screen program's input, a line starting with a space or one that looks like it holds a secret |
| `CommandHistoryRepository` | Encrypted command history for saved SSH connections only (Telnet and serial sessions get no listener). AES-256-GCM per row with the connection id as AAD, a keyed HMAC for repeats, both keys derived by HKDF from one key in the credential store. Checks the settings at each command; reads and writes nothing while the app is locked; deletes under `secure_delete` |
| `CompletionController`, `completion_engine.dart` | Suggestions from that history and from snippets, on request or while typing; they only type text, never Enter |
| `MultiRunService` | Runs a snippet on several saved servers, 4 at a time, through `RemoteAccess` with the command policy checked again before each send. Output in memory only, capped at 1 MiB per server |
| `ForwardingService` | Tunnels on top of a connection. `socks_server.dart` answers SOCKS5 clients (CONNECT only), `tunnel_pipe.dart` moves and counts bytes, `ForwardAutoStarter` starts marked rules, and those lost with their connection, when a server is connected |
| `KeepAlive` | Asks the server for a sign of life and declares the connection lost after three intervals in which nothing arrived |
| `TransferQueue` | Uploads and downloads on top of a connection; see [Files and transfers](#files-and-transfers) |

**Connections are shared.** Split panes, SFTP and forwards reuse a live
connection. Each user calls `retain()`, and the connection closes when the last
one calls `release()`. Nothing else may close it, which is why a
`ConnectCancellation` is disarmed as soon as connecting succeeds.

**Split panes follow the origin.** An SSH pane splits onto the same connection,
a Telnet pane opens a second line, and a serial port does not split. A saved
pane records its kind (`ssh` or `endpoint`); a layout saved before kinds existed
reads as SSH.

**Terminals survive navigation.** The workspace stays mounted behind the other
pages, so moving around the app never interrupts a session.

**Private keys are read late.** The public key is offered first. The private key
is read and decrypted only after the host key is accepted and the server asks
for a signature.

**SFTP has two channels.** `SshConnection` opens one for browsing and one for
transfers, so that a copy does not hold up a listing. A server that allows only
one session gets both over one channel. A channel that stopped answering is
replaced without closing the connection.

## Files and transfers

Everything is in `lib/features/sftp/`.

| File | Role |
| --- | --- |
| `sftp_session.dart` | The file browser's connection. It lives outside the page, so leaving the page keeps it |
| `file_source.dart`, `remote_fs.dart` | One interface for the files of this computer and of a server |
| `file_operations.dart` | Move, delete and change permissions: one job at a time per side, with progress and stop, outside the page |
| `file_search.dart`, `file_preview.dart`, `directory_size.dart` | Search by name, preview and folder size, over SFTP only |
| `transfer_queue.dart` | The queue: order, priorities, limits, pause, resume, cancel, loading at start and saving at exit |
| `transfer_job.dart`, `transfer_upload.dart`, `transfer_download.dart` | One transfer: list the folder, check space and what is at the destination, copy, check, put in place |
| `transfer_run.dart` | Guards each request of a running job: stops it when asked, and treats a server that is silent for 60 s and does not answer a 15 s ping as lost |
| `transfer_recovery.dart` | Reconnects, once for each server, with growing waits. Gives the transfers back to the queue, or up |
| `transfer_connections.dart` | Finds or opens the connection of a transfer. Compares address, user and host key with those it began on, and answers no question when nobody asked |
| `transfer_partial.dart` | Names of partial copies, and the 64 KiB compared before one is continued |
| `transfer_checksum.dart` | SHA-256 here and on the server (`sha256sum`, `shasum`, `sha256` or `openssl`), subject to the command policy |
| `transfer_store.dart` | Collects changes and writes them to the database at most once a second |
| `transfer_overview.dart`, `transfer_notices.dart`, `lost_servers.dart` | What the page and the messages say. A lost server is told once, whoever noticed it |
| `folder_compare.dart`, `sync_plan.dart`, `folder_sync.dart` | Compare two folders; turn the differences into a plan (pure); carry it out through the transfer queue, deleting last |
| `text_file_edit.dart`, `text_content.dart`, `text_diff.dart` | The editor's reading and saving (checksum before saving, private temporary file, rename), line endings and encoding, and the line comparison |

The life of a transfer. The states are `TransferStatus`; the steps inside them
are `TransferPhase`, which is not stored:

```mermaid
stateDiagram-v2
  state "Needs you" as Needs
  [*] --> Queued: you copy something
  Queued --> Active: its turn
  Active --> Completed: copy checked and in place
  Active --> Paused: Pause
  Paused --> Queued: Resume
  Active --> Interrupted: connection lost
  Interrupted --> Queued: connected again
  Interrupted --> Needs: question, other server, or tries used up
  Active --> Needs: source changed, or a file is in the way
  Needs --> Queued: you answer
  Active --> Failed: error
  Active --> Cancelled: Cancel

  state Interrupted {
    [*] --> Waiting
    Waiting --> Reconnecting: 2 s, 4 s, 8 s, up to 1 min
    Reconnecting --> Authenticating: host key is the trusted one
    Authenticating --> Opening: signed in
    Opening --> [*]: same server as before
    Reconnecting --> Waiting: no answer
    state "Opening SFTP" as Opening
  }
  state Active {
    [*] --> Validating: a partial copy exists
    [*] --> Copying: nothing there yet
    Validating --> Copying: source and partial copy match
    Copying --> Checking: all bytes arrived
    Checking --> [*]
  }
```

"Needs you" is `interrupted` with the phase `needsAttention`, `paused` with
`needsDecision`, or `failed` with the reason `sourceChanged`. Inside a folder,
a changed file fails by itself and the rest is copied. Queued, paused and
interrupted transfers can be cancelled too.
**Retry** queues a failed or cancelled transfer again.

Rules the engine keeps:

- **Never write to the real name.** Data goes to a partial file made
  exclusively, with mode 0600, in the destination's folder. The exceptions are an
  existing file in a folder that is not writable, and a file the user chose to
  continue.
- **Trust the files, not the database.** When continuing, the length of the
  partial file counts, not the number stored. A download is forced to disk every
  32 MiB. What came after that is searched for blocks of zeros, which a power
  cut can leave, and then the last 64 KiB are compared with the source; if they
  differ, the part that was forced is tried. An upload goes back up to 2 MiB,
  as the last writes may have arrived out of order.
- **The user agreed to what was seen.** A replacement is checked against the
  size and date shown when it was agreed to.
- **Recovery is for a lost connection only.** A wrong password, a full disk or
  a missing file is not retried.

What happens on the wire after a drop is in
[SECURITY_ARCHITECTURE.md](SECURITY_ARCHITECTURE.md#file-transfers).

## Typing on Linux

On Linux a typed letter makes a round trip through the input method before it
comes back as text, while <kbd>Enter</kbd> acts at once. Typed fast, Enter
overtook the letters before it. `KeyOrder` (`core/platform/key_order.dart`,
installed in `bootstrap.dart`) hands on one key at a time, each after the text
of the one before. The Linux runner also runs Dart on a thread of its own, so
that encryption does not stop the window.

## Integrations and local programs

| Class | Role |
| --- | --- |
| `LocalProcessRunner` | The one way the app starts a program on this computer: full path, arguments as a list (no shell), the environment it is given, a timeout that kills the whole process tree, capped output, and only the program name, exit code and sizes in the log. `start()` streams output for Ansible |
| `ExternalToolLocator` | Finds `aws`, `doctl`, `az` and `ansible-playbook` on `PATH`, in their usual folders, or at the path saved in Settings → Integrations |
| `CloudImportService` | Runs the cloud CLI's read-only identity and list commands with telemetry and prompts off, parses the output as untrusted input in another isolate (`CloudParsers`, at most 16 MiB), and plans the import (`cloud_import_plan.dart`: new, already imported, address changed, no longer in the cloud) |
| `AnsiblePlan`, `AnsibleRunner` | Resolve the chosen servers (group settings applied), leave out those Ansible cannot reach without a terminal (password logins, proxies, policy Off, Read-only outside check mode), write a names-only inventory and config into a 0700 temporary folder, and run `ansible-playbook` with BatchMode and a `KnownHostsCommand` that accepts only fingerprints trusted in the app |
| `VaultAgentServer` | A per-run ssh-agent on a Unix socket in a private folder: lists and signs with the selected keys only (passing agent-login hosts through to the user's agent), refuses SHA-1 RSA and every other request, keeps keys in memory, and is removed after the run. Linux and macOS only |
| `LaunchRequestParser`, `LaunchLinkListener` | Parse `--open`, `--open-sftp` and `handulink://open/{ssh,sftp}/<id>`, wait for the app lock, check the matching switch in Settings → Integrations, find the saved record and ask before opening it |

The capability registry (`core/platform/capabilities.dart`) decides per
system what is offered, and Settings → Platform support shows it: serial,
Ansible, cloud import, launch links, agent forwarding and security keys are
not offered on Android; Ansible is not offered on Windows; `handulink://`
links only on Linux and Windows; biometric unlock not on Linux.

## Android

The code is shared with the desktop apps. `PlatformInfo.isAndroid` covers what
the system does differently, and `shared/layout.dart` covers screen size:
`Layout.isPhone` picks the phone layout, `Layout.isTouch` the larger touch
targets. A tablet gets the desktop layout with touch targets.

- **Sessions in the background.** `BackgroundSessions` runs a foreground service
  (`SessionService.kt`) exactly while something is connected, connecting or
  about to reconnect, interrupted transfers included. **Disconnect all** in
  its notification also ends the attempts to reconnect. Swiping the
  app away ends the sessions.
- **Files.** The app sees only its own folder, "Phone files". Files come in
  through the system picker and go out through the system save dialog, so it
  needs no storage permission. The picker leaves a copy in the app cache, which
  may be a private key; `withPickedFile` deletes it.
- **Typing.** On-screen keyboards send text, not keys. The key bar adds the
  missing keys, and its Ctrl and Alt are applied to the next character in
  `TerminalSession`.
- **No ssh-agent and no `~/.ssh`**, so those options are hidden, and so are
  agent forwarding and security keys.
- **Biometric unlock** uses `local_auth` (BiometricPrompt), which needs a
  `FlutterFragmentActivity`; the save dialog and the update installer use the
  Activity Result API.

## Data

SQLite through Drift, in WAL mode. Migrations live in
`data/migrations/migrations.dart`, with a schema dump per version in
`drift_schemas/`.

- A database that fails its integrity check is renamed, never deleted, and the
  app starts with an empty one and says so.
- A database from a newer version is refused and left untouched.
- A restore is swapped in at the next start; the replaced database is kept.
- A restored backup loses its unfinished transfers before it is used.
- JSON imports are atomic, including the secrets they write. Records that are
  not valid are left out and listed.
- Settings are read field by field: one that is damaged returns to its
  default, or to the safe value for the app lock and the host key policy. A
  change that cannot be saved is taken back.

## Security model

Diagrams: [SECURITY_ARCHITECTURE.md](SECURITY_ARCHITECTURE.md).

| Risk | What the app does |
| --- | --- |
| Secrets on disk | Passwords, private keys, passphrases, proxy passwords, secret environment values, the command history key and the biometric unlock record go only to the OS credential store (on Windows, the plugin's DPAPI-encrypted file, guarded by `SecretFileGuard`). SQLite holds references. A test dumps every table to prove it |
| Android cloud backup | Switched off, so hosts and settings are not copied to Google. Use the app's own encrypted export |
| No credential store available | Saving fails with an explanation. There is no plaintext fallback |
| Man in the middle | Every host key is checked. Unknown keys need a decision. A changed key shows a warning with both fingerprints and offers only "abort" or "replace", never "connect once" |
| Revoked keys | A key marked as revoked, in an import or on the Known hosts page, is rejected on every host |
| Secrets in logs and reports | `AppException` messages, log entries and diagnostics pass through `core/security/redaction.dart`. This is a safety net; code must not log secrets to begin with |
| Log file | The redacted log is also written to `logs/` in the data folder (at most 3 files of 1 MB, off switch and delete button in Settings → Diagnostics). It sits next to the database with the same file permissions, and holds host and user names like the database does. Reports include it only when the user copies or saves one |
| Exports | Plain exports have no stored secrets (free text the user typed is exported as written). Secrets require encryption: AES-256-GCM with an Argon2id key (19 MiB, 2 passes) |
| Destructive snippets and pastes | Confirmation for commands that look destructive and for multi-line pastes |
| Commands the app runs for the user | Each saved server has a policy for commands run without a terminal: ask before changes (default), read-only, or off. It is checked when the user starts the command and again just before it is sent; an approval covers one run, and an import cannot loosen it. See [project/ARCHITECTURE_EVOLUTION.md](project/ARCHITECTURE_EVOLUTION.md) |
| Text from servers | Names and messages that a server, or other people on it, choose (process names, mount points, SSH greetings, HTTP status text, the error output of a failed command) are shown without control characters or characters that reorder text (`printable` in `core/utilities/format.dart`). Parsers do not let such a name pass for another entry: monitoring output is split at markers carrying a random value per poll, a process line needs more numbers than a name can hold, and df rows are checked against /proc/mounts |
| Transfers | Partial files, a check of server, source and partial copy before continuing, and no question or new trust while reconnecting unattended |
| Unattended computer | App lock with an Argon2id verifier in the credential store. It locks after a time without input, time asleep included. It hides and blocks the window; sessions keep running and the database is not encrypted. Biometric unlock is allowed only after the passphrase was typed once since start, and only while a passphrase-sealed record in the credential store says it is on |
| Proxies | The proxy carries the first hop; host keys are still checked end to end. Failure is an error, never a direct connection |
| Agent forwarding | Off by default; Ask confirms each key; the server can list and sign only; signatures go to Activity; forwarding connections are never pooled |
| Command history | Off by default, per server, encrypted, never in user backups or exports (the pre-upgrade and aside copies of the database keep it, encrypted); Clear all deletes the key |
| External programs | Run only on request, without a shell, with their own sign-in; the app stores no cloud keys. Ansible keys go through a per-run agent |
| Launch links | Name a saved record only; app lock first, then a confirmation |

Not covered: malware running as the same user, and a compromised server.

## Decisions and trade-offs

- **window_manager 0.5, not 0.7.** 0.7 compiles C++ in a build hook even for
  `flutter test`, which makes tests depend on GTK headers.
- **dartssh2** has no compression. The app says so instead of ignoring the
  option silently: ssh_config import lists each unsupported directive.
  Certificates, FIDO keys (through the agent) and agent forwarding are built
  on its `SSHIdentity` and agent hooks; it is used as a caret range, not
  pinned.
- **No native PTY in 0.4.0.** A local terminal and Mosh would need one, so
  they are not built; Ansible runs without a terminal instead.
- **macOS is not sandboxed.** An SSH client needs `~/.ssh`, the agent socket and
  arbitrary files. Distribute with Developer ID, not the App Store.
- **macOS uses the login keychain.** The data-protection keychain needs a
  provisioning profile.
- **The interface fonts are the app's own.** IBM Plex Sans and Mono are
  bundled in `assets/fonts` and set as the theme's typography, so
  `monoFont` needs no `package`. See `docs/DESIGN.md` for the design
  system.
