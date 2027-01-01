# Security architecture in diagrams

How handuLINK connects to each service, where it keeps credentials, and what
the app lock does and does not protect. The diagrams follow the code; each
section names the files to check them against.

- [The whole picture](#the-whole-picture)
- [How each service is reached](#how-each-service-is-reached)
- [Opening an SSH connection](#opening-an-ssh-connection)
- [Host keys](#host-keys)
- [How credentials are stored](#how-credentials-are-stored)
- [The app lock](#the-app-lock)
- [Encrypted backups](#encrypted-backups)
- [File transfers](#file-transfers)
- [What protects what](#what-protects-what)

Related: [SECURITY.md](../SECURITY.md) (every protection and known limit in
words), [ARCHITECTURE.md](ARCHITECTURE.md) (the code),
[NETWORK_OPERATIONS.md](NETWORK_OPERATIONS.md) (every network call, checked by
a test) and [PRIVACY.md](../PRIVACY.md).

## The whole picture

There is no handuLINK server, account or telemetry. The app on your computer
talks straight to your servers. Three boundaries matter: the app itself, your
user account on this computer, and the network.

```mermaid
flowchart TB
  user([You])

  subgraph device["Your device, your user account"]
    direction TB
    subgraph app["handuLINK process"]
      direction TB
      lock["App lock<br/>gate in front of the interface"]
      ui["Interface<br/>terminal, files, forwards, settings"]
      services["Services<br/>sessions, transfers, forwards, monitor"]
      vault["CredentialVault<br/>the only code that joins<br/>a record with its secret"]
      ssh["SSH core<br/>host key check, sign-in, channels"]
    end
    store[("Credential store of the system<br/>encrypted<br/>passwords, keys, passphrases")]
    db[("SQLite database<br/>not encrypted<br/>names, hosts, settings,<br/>trusted host keys, transfer list")]
    files[("Log, downloads and partial copies<br/>log is redacted")]
    agent["ssh-agent<br/>optional"]
  end

  subgraph net["Network, not trusted"]
    proxy["Your proxy<br/>optional"]
    jump["Your jump hosts<br/>optional"]
    server["Your SSH servers"]
    other["Your endpoints<br/>HTTP(S), Telnet"]
    github["GitHub releases<br/>update check only"]
  end

  user --> lock --> ui --> services
  services --> ssh
  services --> vault
  vault -->|secret values| store
  vault -->|references only| db
  services --> files
  services -->|activity, transfers| db
  ssh -->|asks for one credential| vault
  ssh -.->|asks for signatures| agent
  ssh ==>|SSH, encrypted| server
  ssh -.-> proxy -.-> server
  ssh -.-> jump -.-> server
  services -->|only when you ask| other
  services -->|HTTPS, can be turned off| github

  classDef secret fill:#0f5132,stroke:#0a3622,color:#ffffff
  classDef plain fill:#664d03,stroke:#4d3a02,color:#ffffff
  classDef outside fill:#41464b,stroke:#2b2f32,color:#ffffff
  class store,vault secret
  class db,files plain
  class proxy,jump,server,other,github outside
```

Green holds secrets. Brown is readable by anyone who can read your account's
files. Grey is outside your device.

## How each service is reached

```mermaid
flowchart LR
  subgraph app["handuLINK"]
    term["Terminal"]
    sftp["File browser, text editor"]
    xfer["Transfers, synchronising"]
    fwd["Port forwards"]
    socks["SOCKS5 server of the app<br/>on 127.0.0.1 by default"]
    mon["Server monitor, snippets"]
    ans["Ansible, cloud import"]
    ep["Endpoint checks"]
    tel["Telnet terminal"]
    ser["Serial terminal"]
    upd["Update check"]
  end

  mgr["ConnectionManager<br/>one verified SSH connection<br/>shared by its channels"]

  term -->|shell channel| mgr
  sftp -->|SFTP channel| mgr
  xfer -->|SFTP channel of its own| mgr
  prog["Programs on your computer"] -->|no login| socks --> fwd
  fwd -->|direct-tcpip, forwarded-tcpip| mgr
  mon -->|exec channel| mgr
  mgr ==>|SSH, host key always checked| srv["Your SSH server"]
  srv --> target["Services behind it"]

  ans -->|runs the program you installed| tool["ansible, aws, doctl, az"]
  tool --> cloud["Their own servers"]
  ep -->|HTTPS certificate checked or pinned| web["Your HTTP(S) endpoints"]
  tel -->|not encrypted, the app says so| dev["Telnet device"]
  tel -.->|or inside an SSH channel| mgr
  ser -->|cable| port["Serial port"]
  upd -->|HTTPS to GitHub hosts only| gh["GitHub releases"]
```

| Service | Protocol | Server proven by | Signs in with | Started by |
| --- | --- | --- | --- | --- |
| SSH terminal, SFTP, forwards, monitor, snippets | SSH 2 | Host key you trusted | Password, key, certificate, agent, keyboard-interactive | You, an option you turned on, or reconnecting after a drop (can be turned off) |
| Jump host | SSH inside SSH | Its own host key, checked separately | Its own credential | The connection that uses it |
| Proxy (SOCKS5, HTTP CONNECT) | TCP | Not proven; the SSH host key is still checked end to end | Optional login from the credential store | The connection that uses it |
| HTTP(S) endpoint check | HTTP, TLS | System authorities, or the exact certificate you pinned | Nothing is sent | You |
| Telnet, serial | Plain text | Not proven | Nothing is sent by the app | You |
| `ssh-agent` | Local socket | Your user account | Not applicable | A connection set to use it |
| `aws`, `doctl`, `az`, `ansible` | The tool's own | The tool | The tool's own sign-in | You |
| GitHub | HTTPS | System authorities, fixed host list | Nothing is sent | Once a day while on, or you |

Browsing and transfers each have an SFTP channel on the same connection, so a
large copy does not hold up the file browser. A server that allows only one
session for each connection gets both over the same channel. The SOCKS5 server
behind a dynamic forward is the app's own: it takes connections only, and the
SSH server looks up the names.

Code: `lib/features/ssh/`, `lib/features/terminal/backends/`,
`lib/features/port_forwarding/`, `lib/features/protocols/`,
`lib/features/updates/`.

## Opening an SSH connection

The order is the point: nothing that identifies you or unlocks anything is
sent before the server has proven who it is.

```mermaid
sequenceDiagram
  autonumber
  actor U as You
  participant M as ConnectionManager
  participant C as SshConnector
  participant H as HostKeyVerifier
  participant V as CredentialVault
  participant K as Credential store
  participant S as SSH server

  U->>M: Open a terminal or the files of a server
  M->>C: Connect (route, timeouts, keep-alive)
  C->>S: TCP, direct or through your proxy or jump host
  S-->>C: Key exchange and host key
  C->>H: Is this key trusted for this host and port?
  alt trusted
    H-->>C: Yes
  else unknown or changed
    H->>U: Show the fingerprint and ask (strict policy: refuse)
    U-->>H: Trust or abort
  else revoked
    H-->>C: Refuse, no question
  end
  Note over C,S: The channel is now encrypted to a server you trust
  C->>V: The credential of this connection
  V->>K: Read one entry by its name
  K-->>V: Secret
  V-->>C: Secret, in memory only
  C->>S: Sign in (key signature or password)
  S-->>C: Accepted
  C-->>M: Verified connection
  M-->>U: Terminal, SFTP and forwards open channels on it
```

A jump host goes through the same steps, with its own host key and its own
credential, before the connection to the next server starts inside it. A
proxy that fails ends the attempt; the app never connects directly instead.

The app may ask you more: a password that is not saved, a passphrase, a second
step such as a code, or a touch on a security key. When it reconnects by itself
for a transfer there are no questions: what would need one ends the attempt.

## Host keys

```mermaid
flowchart TD
  key["Server presents a host key"] --> rev{"Marked as revoked?"}
  rev -->|yes| refuse["Refuse"]
  rev -->|no| known{"Trusted for this<br/>host and port?"}
  known -->|yes| ok["Continue to sign-in"]
  known -->|no| strict{"Strict policy?"}
  strict -->|yes| refuse
  strict -->|no| kind{"Seen this host before?"}
  kind -->|never| ask["Show the fingerprint, ask"]
  kind -->|"different key"| warn["Warn: the key changed, ask"]
  ask -->|trust| save["Store the key for this host"] --> ok
  warn -->|"replace deliberately"| save
  ask -->|abort| refuse
  warn -->|abort| refuse
```

There is no "connect anyway without checking". An unknown key can also be
accepted for one connection without being stored; a changed key cannot.

The stored keys can be changed on the **Known hosts** page as well, without
connecting. Every change is made by you and confirmed:

```mermaid
flowchart LR
  paste["You paste a public host key"] --> first{"Is a key of this type<br/>trusted for the host?"}
  first -->|no| add["Show its fingerprint<br/>Trust key"]
  first -->|yes| repl["Show old and new fingerprint<br/>Replace key"]
  file["known_hosts file"] -->|import| list
  add --> list[("Trusted host keys")]
  repl --> list
  list -->|"Mark as revoked"| rev["Refused on every server"]
  list -->|Remove| ask["Next connection asks again"]
  rev -->|Remove| ask
```

Code: `lib/features/ssh/host_key_verifier.dart`,
`lib/features/known_hosts/`, `lib/domain/services/known_hosts.dart`.

## How credentials are stored

A saved credential is split in two. The database row says that a credential
exists and what it is called; the value is in the operating system's
credential store under a name made from the row's id.

```mermaid
flowchart LR
  form["You type a password<br/>or import a key"] --> vault["CredentialVault"]
  vault -->|"1. the secret first"| store
  vault -->|"2. then the row"| row

  subgraph db["SQLite, not encrypted"]
    row["credentials<br/>id, label, user name<br/>secret_ref = credential.ID.password"]
  end

  subgraph os["Credential store, one per system"]
    store{{"SecretStore"}}
    store --> mac["macOS<br/>login Keychain"]
    store --> win["Windows<br/>file encrypted with DPAPI<br/>for your account"]
    store --> lin["Linux<br/>Secret Service<br/>GNOME Keyring, KWallet, KeePassXC"]
    store --> andr["Android<br/>AES-GCM, key wrapped by<br/>the Android Keystore"]
  end

  store -.->|"no store available"| fail["Saving fails<br/>never plain text"]
  form -.->|"Don't remember"| mem["Memory only<br/>cleared when the app locks or quits"]

  classDef secret fill:#0f5132,stroke:#0a3622,color:#ffffff
  classDef plain fill:#664d03,stroke:#4d3a02,color:#ffffff
  classDef stop fill:#842029,stroke:#58151c,color:#ffffff
  class store,mac,win,lin,andr,mem,vault secret
  class row plain
  class fail stop
```

Every name starts with `io.github.hhandoo.handu_connection_manager.`:

| Name in the credential store | Holds |
| --- | --- |
| `credential.<id>.password` | A saved password, also a proxy's |
| `key.<id>.private` | A private key |
| `key.<id>.passphrase` | The passphrase of that key, if you saved it |
| `connection.<id>.env.<varId>`, `group.<id>.env.<varId>` | A secret environment variable |
| `command-history.key.v1` | The key that encrypts the optional command history |
| `app.lock.verifier` | Salt and hash of the app passphrase, never the passphrase |
| `app.lock.biometric` | The sealed record that allows biometric unlock |

Rules the vault keeps:

- **Order.** The secret is written before the row and deleted after it, so a
  crash can leave an unused secret but never a row that points to nothing.
- **Ownership.** The vault reads only the name that belongs to the row's own
  id. An edited or restored database that points a password at
  `app.lock.verifier`, or at another record's secret, gets nothing.
- **No plain-text fallback.** Without a credential store, saving fails.
- **Security keys.** For FIDO2 keys only the public key is stored. The private
  part stays in the hardware.
- **Nothing in logs.** Messages pass a redaction filter, and errors from the
  store are logged without their text.

Code: `lib/features/credentials/credential_vault.dart`,
`lib/data/secure/secure_secret_store.dart`,
`lib/data/secure/secret_file_guard.dart`.

## The app lock

The lock stops someone who sits down at your unlocked computer from using
the app. Sessions keep running behind it.

```mermaid
stateDiagram-v2
  [*] --> Locked: app starts, lock is on
  [*] --> Open: app starts, lock is off
  Locked --> Checking: passphrase typed
  Checking --> Open: hash matches
  Checking --> Locked: wrong, delays grow after 3 tries (30 s at most)
  Open --> Locked: no input for the set time, time asleep included
  Open --> Locked: Lock now
  Open --> Locked: Android app goes to the background
  Locked --> Open: biometrics, only after the passphrase was typed once since start
  Locked --> Missing: passphrase record is gone
  Missing --> Open: lock turned off, refused while sessions are open

  note right of Locked
    Interface not drawn, no focus, hidden from screen readers.
    Toasts held back.
    Passwords you chose not to save are forgotten.
  end note
```

Timers stand still while a computer sleeps, so the app also looks at the clock:
every 30 seconds, when its window comes to the front, and at the first key,
click or mouse movement. If the time has passed, that first key or click only
locks. Keys, clicks and text from an on-screen keyboard start the period again;
output from a server does not. A damaged lock setting counts as on.

How the passphrase is checked:

```mermaid
flowchart LR
  subgraph set["Setting it"]
    p1["Passphrase"] --> a1["Argon2id<br/>19 MiB, 2 passes<br/>random 16-byte salt"]
  end
  a1 --> v[("app.lock.verifier<br/>in the credential store<br/>salt + hash")]
  subgraph unlock["Unlocking"]
    p2["Typed passphrase"] --> a2["Argon2id<br/>same salt"] --> cmp{"Compare in<br/>constant time"}
    cmp -->|equal| open["Open"]
    cmp -->|"different,<br/>damaged,<br/>missing"| shut["Stay locked"]
  end
  v --> cmp
```

Biometric unlock is optional and never replaces the passphrase at start,
because only the passphrase opens the record it depends on:

```mermaid
flowchart LR
  pass["Passphrase typed once<br/>since the app started"] --> kdf["Argon2id<br/>its own salt"]
  kdf --> rec[("app.lock.biometric<br/>AES-256-GCM")]
  rec -->|opens| arm["Armed until<br/>the app quits"]
  rec -->|"does not open"| off["Biometric unlock<br/>is turned off"]
  arm --> sys["The system checks<br/>fingerprint or face"]
  sys -->|yes| open["Opens later locks"]
```

What the lock is **not**: it is a gate in the interface, not encryption of the
database. Someone who can read your account's files, or change the running
program, gets past it. The secrets stay protected by the credential store;
use disk encryption for the rest.

Code: `lib/features/settings/app_lock.dart`,
`lib/features/settings/biometric_unlock.dart`.

## Encrypted backups

```mermaid
flowchart LR
  data["Connections, keys<br/>and passwords you selected"] --> choice{"Include secrets?"}
  choice -->|no| plain["Readable JSON<br/>no passwords or keys"]
  choice -->|yes| kdf["Your passphrase<br/>Argon2id, 64 MiB, 3 passes<br/>random salt"]
  kdf --> aes["AES-256-GCM"] --> file["Encrypted file"]
  file -.->|"wrong passphrase or changed file"| no["Refused"]
```

A plain export cannot hold secrets. The passphrase is not stored and cannot
be recovered. Code: `lib/features/settings/backup_service.dart`.

## File transfers

A transfer may be stopped at any moment: the network drops, the computer
sleeps, the app is closed. Two things must hold then. A file under its real
name is complete, and a copy continues only when it is still the same file on
the same server.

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

"Needs you" is shown in the list as interrupted or paused, or as failed when
the source changed, with a button for what is missing. When you disconnect
yourself, an interrupted transfer does not try to reconnect; it waits until you
resume it or connect again. After the app was closed it waits until you resume
it, unless **Continue after a restart** is on. Queued, paused and interrupted
transfers can be cancelled too.
**Retry** queues a failed or cancelled transfer again.

This is what happens when the connection drops at 7 GB of a 10 GB download,
with the default settings and SHA-256 checks on:

```mermaid
sequenceDiagram
  autonumber
  participant T as Transfer queue
  participant D as Local database
  participant F as Partial copy
  participant C as SshConnector
  participant S as SSH server

  S-->>F: 7 of 10 GB
  Note over T,S: The connection drops
  T->>D: Interrupted, 7 GB, size and date of the source
  Note over T: Wait 2 s, then twice as long after each failure
  T->>C: Connect to the saved server, no questions allowed
  C->>S: TCP, key exchange
  S-->>C: Host key
  Note over C: Is it the trusted key?
  C->>S: Sign in with the saved login
  S-->>C: Accepted
  C-->>T: Connected
  Note over T: Same address, user and host key as before?
  T->>S: Size and date of the source now?
  S-->>T: Unchanged
  T->>S: Read the 64 KiB before the 7 GB mark
  T->>F: Read the same part
  Note over T: Equal?
  S-->>F: The remaining 3 GB
  T->>F: Is the size exactly 10 GB?
  T->>S: SHA-256 of the source (optional)
  T->>F: SHA-256 of the copy
  T->>F: Rename to the real name, in one step
  T->>D: Completed
```

Any "no" on the way stops it before the destination is touched:

| If | Then |
| --- | --- |
| The host key is unknown or changed, or signing in needs you | The transfer waits; nothing is asked until you press the button |
| The saved connection leads to another address, user or host key | It waits; you confirm that it is the same server, or cancel |
| The source has another size or date | It stops; you keep the partial copy, discard it or start again |
| The partial copy does not match | It is not used; that file starts from the beginning, with a note |
| The size or the checksum is wrong at the end | The transfer fails; the destination stays as it was |

An upload works the same way, with the partial copy on the server. There the
last step depends on the server: most replace a file in one step
(`posix-rename@openssh.com`). Without that, the old file is put aside as
`.handulink-old` and put back if the second rename fails. In a folder that is
not writable, an existing file is written in place, cannot resume, and is
incomplete if that stops.

The database holds what is needed to continue, and nothing else:

| Stored | Not stored |
| --- | --- |
| Paths on both sides, direction, state, order and priority | What is in the files |
| The saved connection's id, and the server's name, address, port, user name and host key fingerprint | Passwords, keys, passphrases |
| Size, date and permissions of each source file, how much has arrived, and how much of it was forced to disk | Checksums |
| Your choices (replace, keep both, checks), errors, times | |

The last 200 finished transfers are kept, and all that are unfinished or can
still go on from a partial copy. A restored database backup keeps only
completed transfers, because the others describe a state that is long gone.

Code: `lib/features/sftp/transfer_*.dart`, described in
[ARCHITECTURE.md](ARCHITECTURE.md#files-and-transfers);
[DATABASE_SCHEMA.md](DATABASE_SCHEMA.md#transfers-v5) has the columns.

## What protects what

| If someone has | They can | They cannot |
| --- | --- | --- |
| The network between you and a server | See that you connect, and where | Read or change the session, or pose as the server: its host key would not match |
| Your proxy or jump host | Drop the connection | Read what goes on to the next server, whose key is checked end to end |
| Your unlocked computer, app lock on | See that the app runs; read its files | Use the app's window without the passphrase |
| A copy of the database file | Read server names, addresses, user names, settings, activity, and names and paths of transferred files | Get a password, a key, a passphrase or a stored command |
| A plain export | Read connection details and text you typed | Get a saved password or key |
| An encrypted export | Guess passphrases, slowly | Read or change it unnoticed |
| Your signed-in system account | Usually read your credential store, and so everything | Not protected against: lock your computer |
| Root on a server you use | Control everything on that server | Read your clipboard, saved credentials or other servers. With agent forwarding on, it can ask your agent to sign |

The full list of known limits is in
[SECURITY.md](../SECURITY.md#known-limitations).
