# User guide

This guide walks through everything handuLINK does. New to the
app? Read [Your first connection](#your-first-connection), then come back to
the rest when you need it.

- [Your first connection](#your-first-connection)
- [Connections](#connections)
- [Group settings](#group-settings)
- [Proxies](#proxies)
- [Signing in: passwords, keys and the SSH agent](#signing-in-passwords-keys-and-the-ssh-agent)
- [Host keys](#host-keys)
- [Terminals](#terminals)
- [Command history and suggestions](#command-history-and-suggestions)
- [Telnet and serial connections](#telnet-and-serial-connections)
- [Files (SFTP)](#files-sftp)
- [Transfers](#transfers)
- [Port forwarding](#port-forwarding)
- [Snippets](#snippets)
- [The command palette](#the-command-palette)
- [Ansible](#ansible)
- [Launch links](#launch-links)
- [Server monitor](#server-monitor)
- [Endpoints](#endpoints)
- [Activity](#activity)
- [Backups, export and moving to a new computer](#backups-export-and-moving-to-a-new-computer)
- [Settings](#settings)
- [Updates](#updates)
- [Android](#android)
- [Keyboard shortcuts](#keyboard-shortcuts)
- [Where your data is kept](#where-your-data-is-kept)

## Your first connection

1. Click **New SSH connection** on the **SSH connections** page, or press
   <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>N</kbd> (<kbd>⌘</kbd>+<kbd>N</kbd> on a Mac).
2. Fill in:
   - **Name**: anything that helps you recognise the server, such as `web-01`.
   - **Host**: its address, such as `web-01.example.com` or `192.168.1.20`.
   - **Port**: `22` unless the server uses another one.
   - **User name**: the account you log in with.
3. Choose how to sign in: a password, a key, or your SSH agent (see
   [Signing in](#signing-in-passwords-keys-and-the-ssh-agent)).
4. Click **Save**, then double-click the server.
5. The first time, the app shows the server's **host key fingerprint**. If you
   can, compare it with the one your server administrator gave you, then click
   **Trust & connect**. See [Host keys](#host-keys) for why this matters.

A terminal opens and you are in.

Just want to try a server once? **Quick connect**
(<kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>O</kbd>) takes `user@host:port` and
connects without saving anything. It also understands `telnet host [port]`,
`telnet://host:port` and `serial PORT [baud]`, such as `serial COM3 115200`
or `serial /dev/ttyUSB0` (see [Telnet and serial connections](#telnet-and-serial-connections)).

## Connections

<img src="screenshots/connections.png" alt="The connection list" width="800">

### Organising

- **Groups** are folders. Create one with the folder button above the group
  list, and choose a server's group in its editor. Groups can contain groups.
- **Tags** are free labels, such as `web`, `postgres` or `eu`. A server can have
  several. Filter by tag with the **All tags** menu.
- **Environment** marks a server as Production, Staging, Development or
  Testing. Production servers are shown in red, so you notice where you are.
- **Favourites** (the star) appear on the dashboard and under **Favorites**.
- **Recent** lists the servers you connected to last.

The search box matches names, addresses, user names, tags and groups. Sort by
name, last connected, most used, host or date added.

### Importing

Click **Import** on the connections page:

- **OpenSSH config** reads `~/.ssh/config` (or a file you choose), including
  `Include` files, `ProxyJump`, `IdentityFile` and `SetEnv`. You pick which hosts to
  import, and whether the keys named by `IdentityFile` are imported into the
  app's key store too.
- **handuLINK export** restores a file exported from this app,
  encrypted or plain. It first shows what the file holds. Records you already
  have are kept unless you choose to replace them, host keys in the file are
  trusted only if you tick the box, and forwarding rules come in stopped and
  listening on this machine only. A saved password or key is only linked to a
  connection if the file includes it, or the server is the same. Records that
  are damaged are skipped and listed. A connection whose jump host is missing
  from the file does not connect until you choose one: it never goes direct
  instead. If anything fails while saving, nothing is changed.
- **From a cloud CLI** (Windows, macOS and Linux) lists your servers through
  a cloud's own command-line tool, see below.

### Importing from a cloud

handuLINK does not sign in to any cloud itself. It runs the tool you have
installed and signed in to, and only its read-only commands (who am I, list
servers):

| Cloud | Tool | Sign in first with |
| --- | --- | --- |
| Amazon Web Services | `aws` (AWS CLI) | `aws configure` or `aws sso login` |
| DigitalOcean | `doctl` | `doctl auth init` |
| Microsoft Azure | `az` (Azure CLI) | `az login` |

1. **SSH connections → Import → From a cloud CLI**.
2. Choose the cloud, and a profile, region or subscription if you need one,
   then **Check sign-in**. The app shows the account the tool is signed in
   to (it does not keep the account id; an Azure virtual machine is saved
   with its resource group and name, and its subscription only as a short
   one-way code).
3. List the servers (**List EC2 instances**, **List droplets** or **List
   virtual machines**), tick the ones you want, and choose the address to use,
   the group to put them in, the user name and how to sign in (for example a
   saved SSH key).
4. **Import**. No password or key is copied from the cloud.

Importing again into the same group marks each server as new, already
imported, address changed, or no longer in the cloud; address changes are
saved only for the rows you tick. The tools are found on `PATH` and in their
usual install folders; Settings → Integrations → Program paths takes a full
path when they are elsewhere. The app turns the tools' telemetry off for
these calls and stores no cloud keys. Not available on Android.

### Advanced connection options

In a connection's editor:

| Option | What it does |
| --- | --- |
| Jump host | Connect through another saved server first (like `ssh -J`). Jump hosts can be chained |
| Proxy | Reach the server, or its first jump host, through a saved SOCKS5 or HTTP proxy (see [Proxies](#proxies)) |
| Agent key | With SSH agent sign-in: offer only this key (and its certificates), so the server sees no other |
| Environment variables | Sent to the shell when a terminal opens (see below) |
| Agent forwarding | Off, Ask before each use, or On (see below) |
| Startup command | Runs as soon as the terminal opens, for example `cd /var/www && git status` |
| Keep-alive | How often to tell the server you're still there, so idle connections aren't dropped |
| Request compression | Saved and written to an exported ssh_config, but it has no effect yet: the SSH library the app uses does not support compression |
| Terminal profile | Font, size, colours and cursor for this server |
| Commands from the app | What the app may run on this server outside a terminal (the Server Monitor): Ask before changes (the default), Read-only, or Off |

**Check reachability** (in a connection's menu) tests whether the server
answers, and how fast, without logging in. **Copy ssh command** copies an
`ssh` command that reaches the server as the app does (user, port and jump
hosts, its group's included; a saved proxy and environment variables have no
place on that command line and are left out). The menu also has **Copy
command line** and, when links are on, **Copy launch link**, which open the
connection in this app (see [Launch links](#launch-links)).

### Environment variables

Add variables in a connection's (or group's) editor with **Add variable**.
They are sent when a terminal opens, never with the commands the app runs
by itself (the server monitor, snippets on several servers).

- The server must accept them: OpenSSH accepts only the names listed in
  `AcceptEnv` in `/etc/ssh/sshd_config` (often just `LANG` and `LC_*`). If the
  server refuses one, the terminal shows a notice and the session carries on.
- A variable whose name looks secret (`TOKEN`, `SECRET`, `PASS`, `KEY`,
  `AUTH`…) is ticked **Secret**: its value is masked and kept only in your
  system's credential store. You can tick or untick it yourself.
- A group's variables are sent too; a connection's own variable with the same
  name wins.

### Agent forwarding

Agent forwarding lets a server use the keys in your SSH agent, for example to
`git pull` from a private repository or `ssh` on to another server. Choose it
per connection or group under **Agent forwarding**:

- **Off** (the default).
- **Ask before each use**: the first time the server wants a key, the app
  asks **Allow the server to use your key?** with **Deny**, **Allow once**
  and **Allow for this connection**.
- **On**: the server may use every key in the agent while you are connected.

While you are connected, anyone with root on that server can use your keys
to log in elsewhere as you, so turn it on only for servers you trust. The app
asks before turning it on for a Production server. Every signature the server
asks for is listed in **Activity**, with the key's fingerprint. A terminal
with forwarding gets its own connection: file browsing, tunnels and the
server monitor never share it. Agent forwarding needs an SSH agent on this
computer (desktop only).

### When saved settings change while connected

If you edit a connected server, or its group, the terminal shows **Reconnect
to apply** with a button, **Open with new settings**, that opens a new tab
with the new settings. The open tab keeps the settings it started with.

## Group settings

Right-click a group (or use its menu) and choose **Group settings…** to give
its connections, and those of its subgroups, shared values: username, port,
login, jump host, proxy, connect timeout, keep-alive, compression, terminal
profile, startup command, environment variables, agent forwarding, the
command policy and the environment tag.

- Each field can be **Left to the parent**: it then comes from the parent
  group, or from the app's settings at the top.
- In a connection's editor, fields a group can set show where their value
  comes from, and you choose whether the connection uses the group's value or
  its own.
- Existing connections keep their own values until they choose the group's,
  in their editor or with **Make existing connections use these settings…**,
  where risky fields (login, jump host, forwarding, commands) start unticked.
- Saving lists the connections whose login, route, command policy,
  forwarding or startup command would change, and asks first. A jump host
  chain that loops is refused.
- If a group's jump host, key, proxy or saved password is deleted, the field
  shows as "not set" and does not quietly fall back to the parent's value.
- **Delete group** asks whether its connections **Keep their current values**
  (the default; secret variables are copied into each connection) or **Use
  the parent group's settings**.
- Moving a connection to another group shows first what would change for it.

The connection list, the dashboard, details, **Copy ssh command**, the server
monitor and an ssh_config export all use the values a connection actually
ends up with.
SFTP connections never take group settings.

## Proxies

Settings → **Network** keeps a list of proxies. **Add proxy** asks for:

- **Type**: SOCKS5, or HTTP (the `CONNECT` method).
- **Host** and **Port**, for example `127.0.0.1` and `9050` for Tor, or Orbot
  on Android.
- **Username** and **Password**, if the proxy needs a login. The password is
  kept in your system's credential store. An HTTP proxy receives it
  unencrypted, so use one only on a network you trust.
- **Look up names on the proxy** (SOCKS5, on by default): server names are
  resolved by the proxy, never by this computer's DNS, as Tor needs.

Then choose the proxy under **Proxy** in an SSH or SFTP connection's Route
section, or in a group's settings. The proxy carries the first hop only (the
server itself, or its first jump host). If the proxy cannot be reached, or
refuses, the connection fails: it never falls back to connecting directly.
The server's host key is checked as always.

Deleting a proxy that something uses asks where those connections should go:
another proxy, or **No proxy: connect directly**, which the dialog warns
reveals your address to their servers. Deleting an SSH connection that is the
jump host of others asks the same: it names them, and they go through another
connection or, only if you choose it, directly.

If a proxy only lets through port 443, the SSH server has to listen on 443
too: the proxy decides which ports it will connect to.

An OpenSSH config export (**SSH connections → Export → OpenSSH config**)
does not carry proxies. A host that uses one gets `ProxyCommand false`, with
the proxy named in a comment above it, so `ssh <alias>` fails rather than
connecting directly until you set the proxy up in the file yourself. The
app lists those hosts when the export is saved.

## Signing in: passwords, keys and the SSH agent

| Method | When to use it |
| --- | --- |
| **Password** | Simple, but a key is safer. Tick **Save this password** to keep it in your system's credential store; otherwise the app asks each time |
| **Key** | Recommended. Choose a key from **SSH keys**, import one, or click **Generate…** |
| **SSH agent** | Uses the keys already loaded in your agent: `ssh-agent` on macOS and Linux, the OpenSSH agent service on Windows. Desktop only |

Some servers ask for more than one thing, such as a key and then a password or
a code. The app asks you for each. A saved password is used only when the
server asks for the account's password, never for a code, and one that was
refused is not sent again: you can type another, up to three tries in all. A
password you type can be saved in the credential store; that happens only
after it has worked.

### SSH keys

**SSH keys** in the sidebar lists your keys. You can:

- **Generate** an Ed25519 (recommended), ECDSA or RSA key, with or without a
  passphrase.
- **Import** an existing private key file (OpenSSH or PEM format).
- **Copy the public key** or **save it to a file**, to add it to
  `~/.ssh/authorized_keys` on a server.
- **Forget a saved passphrase**, so the app asks for it again.

Private keys and passphrases are stored only in your system's credential
store, never in the app's database or in a plain file.

### SSH certificates

If your organisation signs user keys with an SSH certificate authority
(`TrustedUserCAKeys` on the servers, step-ca, Vault and so on), choose
**Attach a certificate…** in a key's menu on **SSH keys**. **Kept as**:

- **Pasted text, stored with the key**: paste the one line of the
  `…-cert.pub` file.
- **A file, read at every connection** (desktop): for short-lived certificates
  renewed outside the app. The file is read again at each connection, so a
  renewed certificate is picked up without doing anything here.

The dialog shows the principals, key ID, validity and restrictions. The
certificate is offered before the plain key. An expired or not yet valid
certificate is skipped (Activity notes it) and the plain key is tried. RSA
certificates use `rsa-sha2-256` or `rsa-sha2-512`, never SHA-1.

### Security keys (FIDO2)

handuLINK signs with a FIDO2 key (`sk-ed25519` or `sk-ecdsa`, such as a
YubiKey) **through your SSH agent only**:

1. Load the key into your agent: `ssh-add ~/.ssh/id_ed25519_sk`, or
   `ssh-add -K` for a resident key.
2. On **SSH keys**, **Import** the key file or its `.pub` line. Only the
   public key is saved.
3. Choose **SSH agent** as the connection's login, and optionally the key
   under **Agent key**.

When you connect, the app asks you to touch the key and waits up to 60
seconds. It says clearly when no agent is running or the key is not loaded.
You need an agent with FIDO support: OpenSSH 8.2 or later on Linux, the
Windows OpenSSH agent 8.9 or later, and on macOS an OpenSSH from Homebrew or
similar (the agent that comes with macOS has no FIDO support). Security keys
are not included in exports, and are not available on Android.

### Saved passwords

**Credentials** holds named passwords that several servers can share, such as
a deployment account. Change the password once and every server that uses it
picks up the new one.

## Host keys

Every SSH server has a key that proves its identity. The app remembers each
server's key the first time you connect and checks it every time after that.

- **A new server**: the app shows the key's fingerprint and asks whether to
  trust it. Choose **Trust & connect** to remember it, or connect once without
  remembering it (**Connect once**).
- **A changed key**: the app stops and shows the old and new fingerprints.
  This happens when a server is reinstalled, but it is also what an attacker
  intercepting your connection would cause. If you know why the key changed,
  choose **Replace key & connect**; otherwise, choose **Abort connection** and ask the server's administrator.
  There is deliberately no "connect anyway".

**Known hosts** in the sidebar lists every remembered key. You can import your
existing `~/.ssh/known_hosts`, and:

- **Add key**: trust a server before you first connect. Paste its public host
  key, such as the content of `/etc/ssh/ssh_host_ed25519_key.pub`, which you
  got in a way you trust. The app shows its fingerprint and asks.
- **Replace key**: enter the new key of a server that was reinstalled. The old
  and new fingerprints are shown first.
- **Mark as revoked**: for a key that may have been stolen. It is refused on
  every server, without a question, like a key marked `@revoked` in an imported
  file. Removing the entry undoes that.
- **Remove**: the next connection asks about the key again.

Host key certificates (`@cert-authority` lines) are not supported.

Settings → SSH can make the app **reject unknown hosts** instead of asking,
for when every server you use is already known.

## Terminals

<img src="screenshots/terminal.png" alt="Split terminal panes" width="800">

- **Tabs**: each connection opens in a tab. <kbd>Ctrl</kbd>+<kbd>Tab</kbd> moves
  between them; <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>T</kbd> opens another tab
  on the same connection. <kbd>Ctrl</kbd>+<kbd>1</kbd> to <kbd>Ctrl</kbd>+<kbd>9</kbd> go to a tab by its number
  (<kbd>⌘</kbd>+<kbd>1</kbd> to <kbd>⌘</kbd>+<kbd>9</kbd> on a Mac).
- **Split panes**: <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>D</kbd> splits right,
  <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>E</kbd> splits down. Panes on the same
  server share one connection, so splitting is instant and doesn't log in again.
- **Picking up where you left off**: with Settings → General → On startup set
  to **Restore previous workspace**, your tabs reopen and every server is
  reconnected at once. A passphrase or password several of them share is asked
  for once, and so is a new host key they all present. The tab and pane you
  were in are in front again.
- **Selecting text**: drag with the mouse, or press
  <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>M</kbd> (<kbd>⌘</kbd>+<kbd>Shift</kbd>+<kbd>M</kbd>) to select with the keyboard. The
  arrow keys extend the selection, with <kbd>Ctrl</kbd> by words; <kbd>Home</kbd>,
  <kbd>End</kbd>, <kbd>Page Up</kbd> and <kbd>Page Down</kbd> work too. <kbd>Space</kbd> starts
  again at the cursor, <kbd>Enter</kbd> copies and <kbd>Esc</kbd> leaves.
- **The last command's output**: <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>Y</kbd> (<kbd>⌘</kbd>+<kbd>Shift</kbd>+<kbd>Y</kbd>)
  copies it. The app must know where the command began and ended; the
  [prompt marks](#command-history) make that certain.
- **Links**: <kbd>Ctrl</kbd>+click (<kbd>⌘</kbd>+click) a web address to open it in your
  browser, or choose **Open link** from the right-click menu. Only `http` and
  `https` addresses open. When a program shows other text for a link, the app
  shows the real address and asks first.
- **Full screen**: <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>Enter</kbd> (<kbd>⌘</kbd>+<kbd>Shift</kbd>+<kbd>Return</kbd>) gives the whole
  window to the terminal. <kbd>Esc</kbd> still goes to your shell: leave with the
  same keys, <kbd>F11</kbd>, the button at the top edge, or Back on Android.
  <kbd>F11</kbd> by itself makes the app's window full screen.
- **Find**: <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>F</kbd> searches the output,
  with match case, whole word and regular expressions. In a long scrollback the
  search runs once you pause typing; <kbd>Enter</kbd> searches at once.
- **Copy and paste** work like a desktop terminal:
  - With text selected, <kbd>Ctrl</kbd>+<kbd>C</kbd> copies it and clears the
    selection. With nothing selected, <kbd>Ctrl</kbd>+<kbd>C</kbd> interrupts the
    running program as usual.
  - <kbd>Ctrl</kbd>+<kbd>V</kbd> pastes (turn this off in Settings → Terminal if a
    program needs the key). <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>C</kbd>/<kbd>V</kbd>,
    <kbd>Ctrl</kbd>+<kbd>Insert</kbd> and <kbd>Shift</kbd>+<kbd>Insert</kbd> work too.
    On a Mac use <kbd>⌘</kbd>+<kbd>C</kbd>, <kbd>⌘</kbd>+<kbd>V</kbd> and
    <kbd>⌘</kbd>+<kbd>A</kbd>.
  - Right-click opens a menu with only what applies, such as Copy (with a
    selection), Paste, **Open link**, Find, the splits and **Settings of this
    terminal**.
  - Pasting several lines asks first, so a stray paste can't run commands you
    didn't mean to. A single pasted line waits for <kbd>Enter</kbd>.
  - Settings → Terminal can copy text as soon as you select it.
- **Toolbar**: above the terminal, buttons for copy, paste, select all, find,
  clear, scroll to the bottom, new tab, reconnect, disconnect, full screen and
  terminal settings. Hover a button to see its shortcut.
- **Zoom**: <kbd>Ctrl</kbd>+<kbd>=</kbd> and <kbd>Ctrl</kbd>+<kbd>-</kbd>;
  <kbd>Ctrl</kbd>+<kbd>0</kbd> resets.
- **Reconnect**: if a connection drops, the app reconnects on its own (Settings
  → General sets how many times), or press <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>R</kbd>.
  If it was a tab you are not looking at, the tab is marked and a message
  offers **Show**. A server that stops answering counts as lost after three
  keep-alive intervals without a sign of it, about two minutes with the
  default of 30 seconds.
- **Profiles**: Settings → Terminal sets the font, size, colour theme, cursor,
  scrollback and bell. A server can use its own profile. **Follow light and
  dark mode** uses a second colour scheme in light mode.
- **Settings of this terminal** in the command palette changes the scheme,
  font, size, cursor and scrollback of one terminal until it is closed. **Reset
  to profile** goes back.

App shortcuts use <kbd>Ctrl</kbd>+<kbd>Shift</kbd> on Windows and Linux so that
plain <kbd>Ctrl</kbd> keys (<kbd>Ctrl</kbd>+<kbd>C</kbd>, <kbd>Ctrl</kbd>+<kbd>R</kbd>,
<kbd>Ctrl</kbd>+<kbd>W</kbd>…) still reach your shell and programs.

## Command history and suggestions

### Command history

Command history is **off by default**, and kept only for the servers you
choose.

1. Settings → **Terminal** → Command history → **Remember typed commands**.
2. In a terminal on a saved SSH connection, click the history indicator in
   the toolbar (**History off**) and choose **Remember commands on this
   server**.

The indicator then shows **Recording**. **Paused** means the server is chosen
but history is off in Settings, or its key cannot be stored. Its menu also
has **Search command history…** (also **Command history…** in the right-click
menu): pick a command and **Insert** types it without running it.

What is kept, and what is not:

- Commands are encrypted on this device with a key held in your system's
  credential store. On Linux that needs a working keyring; without one the
  switch is turned off and says why.
- Never kept: lines typed at password prompts, lines that start with a space,
  lines that look like they hold a password, token or key, lines that match
  your **Never remember** patterns, and anything typed in a full-screen
  program (`vim`, `htop`…). Telnet and serial sessions are never recorded.
  The secret filter knows common forms (`-p`/`--password` options of
  well-known tools, `user:password`, `IDENTIFIED BY`, `sudo -S`, variables
  named like `*_TOKEN=`) but cannot recognise every one: start a line with a
  space, or add a **Never remember** pattern, to be sure it is not kept.
- **Commands kept per server** (1,000 by default, 100 to 10,000) and
  **Forget commands after (days)** (90 by default) limit it.
- **Never remember** patterns: `*` matches anything and `?` one character; a
  word without wildcards also matches that command with any arguments
  (`mysql` matches `mysql -u root`).
- Under **Servers that remember commands**, **Clear** one server's history or
  **Stop remembering** there. Stopping asks whether to delete the commands
  already remembered or keep them; kept ones can still be searched (not
  suggested) until the day limit removes them, and the server stays in the
  list, marked "no longer remembering", so you can clear it later. Turning
  it off from the terminal's history menu keeps them the same way.
  **Clear all history…** deletes every server's history and the key; with
  the app lock on, it asks for your passphrase.
- History is never put in backups or exports, and nothing is recorded or
  shown while the app is locked. The server's own shell history
  (`~/.bash_history`) is not touched.

The app reads the command line from the screen. If your prompt confuses it,
you can mark the prompt for it with the optional OSC 133 marks (the app never
changes your shell itself). For bash 4.4 or later, in `~/.bashrc` on the
server:

```bash
PS1='\[\e]133;A\a\]'"$PS1"'\[\e]133;B\a\]'
PS0='\e]133;C\a'
```

and for zsh, in `~/.zshrc`:

```zsh
PS1=$'%{\e]133;A\a%}'"$PS1"$'%{\e]133;B\a%}'
preexec() { print -n '\e]133;C\a' }
```

### Suggestions

Settings → Terminal → Suggestions → **Command suggestions** offers commands
from the server's history (when it remembers commands) and from your
snippets:

- **Off**.
- **When I ask (Ctrl+Space)**, the default: press <kbd>Ctrl</kbd>+<kbd>Space</kbd>
  at the prompt (on a Mac too, where <kbd>⌘</kbd>+<kbd>Space</kbd> is Spotlight).
- **While I type**: suggestions appear as you type, and <kbd>→</kbd> at the
  end of the line adds the rest of the first one.

<kbd>↑</kbd>/<kbd>↓</kbd> choose, <kbd>Enter</kbd> or <kbd>Tab</kbd> types
the suggestion, <kbd>Esc</kbd> closes the list. A suggestion is only typed,
never run: you press <kbd>Enter</kbd> to run it. Suggestions never appear in
full-screen programs, when a program uses the mouse, or at password prompts.
On phones they appear as chips above the key row.

## Telnet and serial connections

Old switches, routers and boards often offer only Telnet or a serial
console. Both open in the same terminal tabs as SSH. Add them on
**Endpoints → Add endpoint**; their cards have an **Open in terminal**
button, and they are in the command palette.

### Telnet

**Add endpoint → Telnet connection** asks for the host and port (23 by
default) and:

- **Character set**: UTF-8, Latin-1 (ISO 8859-1) or ASCII.
- **Enter key sends**: CR, LF or CR LF, whichever the device expects.
- **Local echo**: Automatic (the device decides), On or Off.
- **Reach through an SSH connection**: the saved SSH server opens the line to
  the device, like `ssh -L`. Only the hop from that server to the device is
  then unencrypted. If that SSH connection is later deleted, the line is
  refused rather than opened directly.

**Telnet is not encrypted**: everything you type, passwords included, can be
read on the network. The app says so in the editor, on the card, as the
terminal's first line, and on the tab. No password is saved and the app never
logs in by itself: the device asks in the terminal. **Check** on the card
opens the line, reads the device's first bytes and closes it without
answering.

### Serial (Windows, macOS, Linux)

**Add endpoint → Serial connection** lists the ports found (**Refresh** looks
again). On Linux, USB adapters are listed by their stable `/dev/serial/by-id`
name, so the same adapter is found in any USB socket. You can also type a
port, such as `COM3` or `/dev/ttyUSB0`. Then set:

- **Baud rate** (any rate the adapter supports), **Data bits**, **Parity**,
  **Stop bits** and **Flow control** (none, XON/XOFF or RTS/CTS).
- **Enter key sends**, **Raise DTR when opening**, **Raise RTS when opening**
  and **Show what I type (local echo)**.

The terminal toolbar has **Send break** and **DTR** and **RTS** toggles. A
serial pane cannot be split or duplicated: one session per port. A serial
pane restored with your workspace waits for you to press Connect.

- **Linux**: if opening fails with "permission denied", add your user to the
  group that owns the port, usually `dialout` (`uucp` on Arch), then log out
  and in again: `sudo usermod -aG dialout $USER`.
- Some boards reset when DTR is raised: untick **Raise DTR when opening**.
- 1.5 stop bits work only on Windows (with 5 data bits); mark and space
  parity are not available on macOS.
- **Android** cannot open serial ports yet. A serial connection saved on
  another computer is shown, but not opened.

A serial cable is not encrypted either: anyone with access to it can read
the line.

## Files (SFTP)

<img src="screenshots/sftp.png" alt="The SFTP browser" width="800">

SFTP connections are saved separately from SSH connections. Saving one never
creates the other, and deleting one never touches the other.

### SFTP connections

<img src="screenshots/sftp-connections.png" alt="Saved SFTP connections" width="800">

**SFTP connections** in the sidebar lists your file servers, with search,
favorites, recent and groups. **New SFTP connection** opens a form with:

- **General**: name, group, tags and notes.
- **Server**: host, port and user name.
- **Authentication**: a password (kept in your operating system's credential
  store, never in the database), a saved password, a key, or the SSH agent.
- **Transfer preferences**: the folder to open on the server and on your
  computer, what to do when a file already exists (see
  [When a file is already there](#when-a-file-is-already-there)), whether copies keep their modification times,
  and whether to show hidden files.
- **Advanced**: connect timeout, keep-alive, and an SSH connection to reach the
  server through (a jump host).

**Test connection** tries the settings without saving them.
**Copy from SSH connection…** fills a new SFTP connection from an SSH one; the
two stay independent afterwards.

### Browsing and copying

Open a server from its row, or pick it at the top of **File browser**. The left
pane is your computer, the right pane the server. You can also browse over an
SSH connection without saving anything: choose **Browse files** on an SSH
connection.

- **Copy** files and folders by dragging them between the panes, or from your
  file manager onto the server pane. Double-clicking a file copies it to the
  other side; <kbd>Enter</kbd> previews it.
- **Move around** with the folder buttons in the path, the back, forward and
  up buttons, or by typing a path (the pencil, or <kbd>Ctrl</kbd>+<kbd>L</kbd>). `~` and paths
  relative to the current folder work too. The house button goes back to the
  start folder.
- **Sort** by name, size, date or type from a column's header or the menu.
  Folders come first. The eye button shows hidden files. Both are remembered.
- **Filter** the folder on show with <kbd>Ctrl</kbd>+<kbd>F</kbd>. **Search in all folders
  below…** in the pane's menu looks for a part of a name, or a pattern such
  as `*.log`, and shows at most 1,000 results. It reads the folders over SFTP,
  so a large tree takes a while; it does not follow links.
- **Right-click** a file or folder (or use its menu) to preview, edit,
  compare, copy to the other side, rename, move, change permissions or owner,
  copy the path or delete. A folder also has **Open terminal here**, which
  opens a new SSH session in that folder.
- Each pane remembers its folder: go to another page and back, and both panes
  are where you left them. The connection stays open too.

The [keyboard shortcuts](#in-the-file-browser) work in both panes.

### Moving, deleting and permissions

- **Delete…** is permanent, here and on the server: there is no recycle bin.
  The question names what goes.
- **Permissions…** sets read, write and execute for the owner, the group and
  others, by ticking boxes or as a number such as `644`. For folders, **Also
  change everything inside the folders** applies it to what is in them.
- **Owner…** sets the user and group by their numbers. Most servers allow
  that only to `root`.
- Large jobs show their progress and can be stopped. They go on when you open
  another page, one at a time for each side. What could not be done is listed.

### Preview

**Preview** shows the first 1 MB of a text file, and PNG, JPEG, GIF, WebP and
BMP pictures of up to 10 MB. Nothing of a server's file is written to this
computer for it.

### Editing text files

**Edit** in a file's menu (<kbd>F4</kbd>) opens a text file of up to 1 MB, on the
server or on this computer. <kbd>Ctrl</kbd>+<kbd>S</kbd> saves, <kbd>Ctrl</kbd>+<kbd>F</kbd> finds.

- Line endings, permissions, owner and group are kept, and a link stays a link.
  If the server does not allow that, or the file has several names (hard
  links), the app asks how to save.
- Before saving, the app checks that the file is still the one you opened. If
  it changed, you choose: **Overwrite**, **Reload**, **Save as…** or
  **Cancel**.
- The new version is written beside the old one and then takes its place, so a
  dropped connection leaves the old version. Where that is not possible, such
  as in a folder you may not write to, the app asks before it writes into the
  file itself. If that stops half way, the file is incomplete until you save
  again.
- When the connection is lost your text stays in the editor: **Reconnect**,
  then save.
- Files that are not UTF-8 text open read-only in the preview.

Your text is kept in memory only until you save it. The app asks before it
closes with unsaved text, but Android may end an app in the background, and
the text is lost then. Above about 250 KB typing may be slow. Access lists
(ACLs) and other extended attributes are not carried over to the new version.

### Comparing and synchronising

The **Compare folders** button in the file browser compares the two folders on
show, with everything in them. It lists what is only on one side, newer on one
side, or of a different size.

- Files of the same size whose times are within 2 seconds count as the same.
  **Compare contents** reads those and compares their SHA-256 checksums, if
  the server can compute them.
- Links are not followed, and at most 100,000 items on each side are compared.
- For a text file of up to 1 MB, the button in its row shows the lines that
  differ. **Compare with the server…** in a file's menu does that for one
  file.

To synchronise, tick the differences, choose **Upload changes**, **Download
changes** or **Both ways, newer wins**, and click **Show plan**. The plan lists
every step, and nothing has been changed yet. Steps that would put an older
file in place of a newer one start unticked.

- **Nothing is deleted** unless you tick **Also delete what is only on …** and
  confirm it. Those files are then gone for good. Deleting comes last: if a
  folder could not be read, a copy failed or you stopped it before that,
  nothing is deleted. **Both ways** never deletes.
- Each file and folder is looked at again just before it is changed. What
  changed since the comparison is left alone and reported. SFTP cannot rule
  out a change in the very moment between the two.
- Copies appear in the transfer list, and go on if you close the window. If
  the connection is lost the synchronisation ends; copies that were under way
  resume as transfers. Compare again for the rest.

### Folder sizes

Folder sizes are **never** measured on their own: walking a large tree can take
a long time and load the server. To measure one, right-click a folder and choose
**Calculate folder size**, or use the Σ button in the pane's toolbar.

- The size is counted in the background, with the folder being read and a
  **Cancel** button.
- Symbolic links are counted but not followed, so a link loop can't run forever.
- Folders that can't be read are listed, and the total is then marked with
  "≥" as **incomplete**: it is never shown as a complete total.
- The result stays until you dismiss it, and shows the number of files and
  folders and how long it took. A size measured earlier is shown as
  **cached**, with when it was measured and a **Recalculate** button. Nothing
  is refreshed in the background.

## Transfers

<img src="screenshots/transfers.png" alt="The Transfers page" width="800">

Everything you copy is a transfer. **Transfers** in the sidebar lists them all;
the panel at the bottom of the file browser shows the same ones. They go on
when you open another page.

### What the states mean

| State | Meaning |
| --- | --- |
| **Queued** | Waits for its turn |
| **Active** | Is being copied or checked |
| **Paused** | You paused it, or it waits for a decision |
| **Interrupted** | Something else stopped it, such as a lost connection. The line below the name says what happens next: waiting to reconnect, reconnecting, signing in, or what it needs from you |
| **Completed** | The whole copy is in place |
| **Failed** | It stopped with an error, shown in the row |
| **Cancelled** | You cancelled it |

Each row has the buttons that make sense now: **Pause**, **Resume**,
**Reconnect now**, **Retry**, **Cancel**, **Open file** or **Open folder**.
When a transfer needs you, the button says so: **Sign in…**, **Check key…**,
**Decide…** or **Continue…**. Click a row for its details: paths, times, what
was checked, and the files of a folder that failed.

**Pause all**, **Resume all**, **Retry failed** and **Clear** are at the top.
**Resume all** leaves out transfers whose server or host key changed: look at
those one by one.

### When the connection drops

1. The transfer becomes **Interrupted**. What has arrived is kept.
2. The app waits 2 seconds and reconnects. After each failure it waits twice
   as long, up to a minute, and gives up after 10 tries. **Reconnect now** does
   not wait.
3. The server's host key is checked as always, and the app signs in with the
   saved login.
4. It checks that the source file still has the same size and date, and that
   the end of the partial copy matches the source.
5. The transfer goes on from there.

The app never asks anything on its own while it reconnects. If a password, a
passphrase, a code, a touch on a security key or a decision about a host key
is needed, the transfer waits, and shows a button for it. That is also so for:

- **Quick connections**, which are not saved: connect again yourself.
- **Another server.** If the saved connection now has another address, user or
  host key, the transfer does not continue until you confirm it.
- **A changed source.** The transfer stops, and **Decide…** lets you keep the
  partial copy, discard it, or restart with the new version.

If the partial copy does not match the source, the app starts that file again
by itself and says so. Disconnecting from a server yourself also interrupts
its transfers, but the app does not reconnect then. They go on when you
connect again.

### After closing the app

Unfinished transfers are still in the list after you close the app, or after a
crash or a power cut. They wait for **Resume**, unless **Continue after a
restart** is on. The end of the partial copy is checked first, so after a crash
or a power cut some of the last data may be copied again.

### Partial files

Until a copy is complete it is a file beside its destination, named like
`.report.pdf.1a2b3c4d5e6f-0.handulink-part`. Only then does it get its real
name, in one step. So a file under its real name is complete, and a file being
replaced stays as it was until that moment. There are three exceptions:

- A few servers cannot replace a file in one step. There the old file is put
  aside as `….handulink-old` for a moment.
- If you may write to a file on the server but not to its folder, the app
  writes into the file itself. Such an upload cannot resume, and stopping it
  leaves the file incomplete; the app warns before you cancel it.
- **Continue it**, for a partial copy that was already there, adds to that
  file.

**Cancel** asks whether to keep the partial copy, so that **Retry** can go on
from it, or to delete it. Removing a failed or cancelled transfer from the
list deletes its partial copy, after asking. If the server cannot be reached,
the partial copy there is removed the next time you connect.

### When a file is already there

Unless the settings say what to do, the app shows both files with their size
and date, and which is newer:

| Choice | What it does |
| --- | --- |
| **Replace** | The new copy takes its place, once it is complete |
| **Replace if older** | Only if the file there is older than the source. Offered when there are several files |
| **Continue it** | For a shorter copy of the same file: adds what is missing, if the part that is there matches |
| **Keep both** | The copy gets a numbered name |
| **Skip** | Leaves the file alone |

With several files you can choose for each one or **For all of them**. A folder
that exists can be merged: files are added to it, and nothing in it is deleted. If a
file appears at the destination only while the transfer runs, the app never
replaces it without asking.

### What is checked

- The **size** of every copy is compared with the source before it gets its
  real name.
- **Check copies with SHA-256** also compares checksums. The server computes
  its own with a program such as `sha256sum`. If it has none, or the
  connection's **Commands from the app** is **Off**, the transfer's details
  say that only the size was checked.
- **Free space** is checked before copying 1 MB or more, on this computer, and on servers
  that can tell.

### Order and limits

Waiting transfers start from the top, those with **High** priority first and
**Low** last. Drag a waiting row, or press <kbd>Alt</kbd>+<kbd>↑</kbd> or
<kbd>Alt</kbd>+<kbd>↓</kbd>, to move it. The priority is in its menu.

Settings → SFTP & transfers:

| Setting | Default | What it does |
| --- | --- | --- |
| When a file already exists | Ask each time | Or always overwrite, overwrite older files, skip, keep both, or continue partial files. An SFTP connection can have its own choice |
| Keep modification times | On | Copies get the date of their source |
| Transfers at once | 2 | 1 to 8 |
| Downloads at once, Uploads at once | 2 each | Never more than the number above |
| Check copies with SHA-256 | Off | See above |
| Keep permissions | Off | Copies get exactly the permissions of their source |
| Keep failed transfers | On | When off, a failed one is removed from the list with its partial copy |
| Continue when connected again | On | When off, interrupted transfers wait until you resume them |
| Reconnect by itself | On | For saved connections, with their saved login |
| Tries before giving up | 10 | 1 to 100 |
| First wait (seconds) | 2 | 1 to 300 |
| Continue after a restart | Off | Once the app is unlocked |

Good to know:

- When you download a folder, a link to a file is copied as that file. Links to
  folders and broken links are left out. When you upload a folder, all links
  in it are left out. So are devices and pipes, both ways. The details list
  what was left out.
- A folder can have at most 100,000 items, 64 levels deep.
- The list keeps the last 200 finished transfers. Unfinished ones stay, and so
  do failed or cancelled ones with a partial copy to go on from.
- There is no speed limit setting, and files cannot be copied straight from
  one server to another.
- Resuming was tested with real OpenSSH servers, on Linux. On Windows, macOS
  and Android the same code runs, but it has not been tried there with long
  transfers.

## Port forwarding

<img src="screenshots/port-forwarding.png" alt="Saved tunnels" width="800">

**Port forwarding** in the sidebar saves tunnels for your servers:

| Type | What it does | Example |
| --- | --- | --- |
| **Local** (`-L`) | A port on your computer reaches a service behind the server | Port 5433 on your computer reaches the database on `localhost:5432` of `db-primary` |
| **Remote** (`-R`) | A port on the server reaches a service on your computer | Show a colleague the dev server running on your laptop |
| **Dynamic** (`-D`) | A SOCKS5 proxy on your computer that sends traffic through the server | Point your browser at `localhost:1080` to browse as if you were on the server's network |

Click **Start** to open a tunnel and **Stop** to close it. Tick **Start
automatically when a terminal connects to this server** to open it on its own.
Tunnels listen on `127.0.0.1` by default, so only your computer can use them.

- A running tunnel shows how many connections are open and how much went
  through. The app does not log where a dynamic tunnel's traffic goes.
- When the SSH connection is lost, the tunnel stops and says so. It starts
  again the next time that server is connected, unless you click **Do not
  start again**. The tunnel does not reconnect to the server by itself.
- A dynamic tunnel is a SOCKS5 proxy without a login. It carries TCP
  connections over IPv4, IPv6 and by name; names are looked up by the server.
  SOCKS4, UDP and incoming connections (`BIND`) are not supported.

## Snippets

<img src="screenshots/snippets.png" alt="Snippets" width="800">

Snippets are saved commands. Placeholders in double braces are filled in when
you run them:

```
journalctl -u {{service:nginx}} -f
```

asks for `service`, suggesting `nginx`.

- **Run** or **Insert** types the command into the focused terminal (Insert
  leaves it for you to press <kbd>Enter</kbd>).
- Commands that look destructive (`rm -rf`, `mkfs`, `shutdown`…) always ask
  first. Tick **Always ask for confirmation before running** to make any
  snippet ask.
- Organise snippets in folders, and with tags.

### Running a snippet on several servers

**Run on…** on a snippet (also in the command palette, and the terminal
toolbar's **Run a snippet on several servers**) runs it on saved servers and
collects the output:

1. Pick servers one by one, or with **Add group** and **Add tag**, then
   **Review…**. Tick **Run with sudo** to run as root: a password is asked for
   only where a server needs one, and kept in memory until that connection
   closes.
2. The review shows, per server, what its command policy allows: servers set
   to **Ask before changes** run it with your confirmation as the approval;
   **Read-only** and **Off** servers refuse changes and are skipped, with the
   reason. The policy is checked again just before each command is sent.
3. Confirm with **Run on N**. A command that looks destructive, on 3 or more
   servers, asks you to type the number of servers first.

Runs go 4 at a time, with live status, exit code and output per server,
**Stop all**, **Re-run failed** and **Copy output**. `{{@host}}`, `{{@user}}`
and `{{@name}}` are filled in for each server. Output stays in memory only
(at most 1 MiB per server) and is cleared when you close the results or the
app locks. Activity records each server's run (command with secrets removed,
exit code and duration), never the output.

## The command palette

Press <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>K</kbd> (<kbd>⌘</kbd>+<kbd>K</kbd> on
a Mac), or click the search box at the top, and start typing: a server's name
to connect, a page's name to open it, or an action such as *split right*,
*lock application* or *new connection*. Outside a terminal, plain
<kbd>Ctrl</kbd>+<kbd>K</kbd> works too. Settings → General changes the letter.

## Ansible

**Automation → Ansible** runs an Ansible playbook on your saved servers with
the `ansible-playbook` installed on your computer. The page appears only on
Linux and macOS, when `ansible-playbook` is found on `PATH` or set in
Settings → Integrations. You need ansible-core and OpenSSH 8.5 or later.

1. **Playbook**: **Choose…** a playbook file.
2. **Servers**: tick the servers to run it on. Some are left out, with the
   reason shown: servers that sign in with a password, servers reached
   through a proxy, servers whose command policy is Off, and Read-only
   servers unless in check mode.
3. **Options**: **Check mode** (on by default: reports what would change and
   changes nothing), **Show differences**, **Become (sudo)** (only where sudo
   needs no password), tags, skip tags and a host limit.
4. **Run check**, or **Run for real…**. The confirmation lists the servers
   and the keys the run may use. A real run on Production servers asks you
   to type how many there are.

Output streams in as it runs; **Stop** ends it and **Save log** saves it.

The run has no terminal, so nothing can be typed into it: only key and agent
logins work, and vault-encrypted files and sudo passwords are not supported.
Host keys are checked against the keys you trusted in handuLINK; an unknown
or changed key stops the run. Keys stored in the app are lent to the run
through a private agent that exists only for that run. Ansible is not
available on Windows (use it from WSL or a server) or Android.

## Launch links

Another program, a script or a desktop shortcut can ask handuLINK to open
one of your saved connections. Settings → **Integrations → Launch links**:

- **Command line** (desktop, on by default): start the app with
  `--open <id or name>` for an SSH connection, or `--open-sftp <id>` for an
  SFTP connection, for example `handu-link --open web-01` with the Linux
  packages (the program's name differs on other systems). While this is on,
  **Copy command line** in an SSH or SFTP connection's menu gives the whole
  line, with the program's full path and the connection's id.
- **handulink:// links** (Linux and Windows, off by default):
  `handulink://open/ssh/<id>` and `handulink://open/sftp/<id>`. While links
  are on, **Copy launch link** in an SSH or SFTP connection's menu gives one. The `.deb`, `.rpm` and Windows
  installer register the link type; a bare AppImage, the `.tar.gz` or a copy
  you built do not. macOS and Android do not pass these links to the app in
  this release.

A request names a saved connection only, never a host, user, password or
command. The app lock comes first, and the app always asks **Open "…"?**
before opening anything. A link that names no saved connection, or a request
of a kind that is turned off, is refused with a message.

## Server monitor

<img src="screenshots/server-monitor.png" alt="Server monitor" width="800">

The monitor shows live figures for Linux servers, read over SSH: nothing is
installed on the server, and nothing runs there while the page is closed.

1. Open **Server monitor** and click **Watch a server**. Repeat for each server.
2. Each server gets a card with CPU, memory, disk, load and network. Click one
   for the details: per-processor usage, every disk, every network interface,
   the busiest processes, and system information.
3. **Live** shows the last 15 minutes. **1 hour** to **7 days** show the saved
   history; Settings → Backup & data sets how long it is kept.
4. **Compare** puts several servers on the same charts. **Export** saves the
   figures as CSV, JSON or a Markdown summary.

Every chart has a table view (the grid button), and can be read with the
keyboard. The monitor reads every 5 seconds by default; the menu at the top
changes that. It pauses while the app is hidden.

The monitor only runs read-only commands, and only on servers whose command
policy allows it.

## Endpoints

**Endpoints** saves the web services your servers run (an admin panel, an API,
Grafana…) so you can check them and open them in your browser.

- **Check** shows whether the service answers, its status and how long it
  took. **Check all** checks every endpoint.
- For a server with a self-signed HTTPS certificate, you can trust that exact
  certificate (by its SHA-256 fingerprint) instead of turning off checks. A
  changed certificate is refused.
- Addresses that contain a password or token are refused, so secrets don't end
  up in the database.

## Activity

**Activity** is a history of what happened: connections and sign-ins, host
key decisions, file transfers, tunnels, endpoint and reachability checks,
and changes to your credentials, keys and configuration. Search it, filter
it by server or type, and export it as CSV or JSON. Settings → Backup & data sets how long it
is kept, or turns it off. The page shows the newest 500 matches; an export
contains all of them.

## Backups, export and moving to a new computer

Settings → **Backup & data**:

- **Export** saves your SSH and SFTP connections, groups, snippets, tunnels, known hosts,
  terminal profiles and endpoints to one JSON file. To include your passwords and keys, the
  export must be encrypted with a passphrase you choose (AES-256-GCM, with
  the key derived by Argon2id). Keep that passphrase: without it, the file
  cannot be read.
- **Import** on the new computer restores the file.
- **Back up database** saves a copy of the whole database (everything except
  secrets, which are never in it). Settings, activity and connection history
  are included; typed command history is not. Restoring one does not bring back
  unfinished transfers, which could otherwise go on from a state long gone.

Before upgrading its database to a new version, the app always saves a copy
of the old one first. These safety copies, kept in the data folder, are
whole copies: they include typed command history, still encrypted.

## Settings

| Section | What's there |
| --- | --- |
| General | What opens at start-up, the command palette key, automatic reconnect |
| Appearance | Light, dark or system theme (also in the top bar), the title bar, accent colour, sidebar density |
| Terminal | Terminal profiles, bell, copy on select, <kbd>Ctrl</kbd>+<kbd>V</kbd>, paste confirmation, command history, suggestions |
| SSH | Default port and user, connect timeout, keep-alive, unknown host keys, OpenSSH config import |
| Network | Saved SOCKS5 and HTTP proxies |
| SFTP & transfers | What to do with existing files, modification times, permissions, hidden files, transfers at once, checksums, reconnecting (see [Order and limits](#order-and-limits)) |
| Security | Where secrets are stored, app lock with a passphrase, changing the passphrase, biometric unlock, and auto-lock time |
| Backup & data | Where the database is, export, import, database backups, how long history is kept |
| Integrations | Paths of the programs the app can run (aws, doctl, az, ansible-playbook), cloud import, launch links |
| Diagnostics | The app's log (with secrets removed), and a report you can copy into a bug report. Both still name hosts, users, connections and file paths: read a report before posting it publicly |
| Platform support | What this device supports: credential store, SSH agent, background sessions… |
| Keyboard shortcuts | Every shortcut |
| About | Version, update checks, links |

If the app cannot save a setting, it says so and the setting goes back to what
it was. If a saved setting is damaged, only that one returns to its default;
a damaged app lock setting counts as on.

### App lock and biometric unlock

Settings → Security → App lock → **Require a passphrase to use the app**
locks the app with a passphrase of your choice, after the time you set and
with **Lock now** (or *lock application* in the command palette). **App
passphrase → Change passphrase…** changes it. The time is 15 minutes unless you
change it; `0` turns locking after inactivity off. Keys, clicks and typing on a
phone's keyboard count as activity, output from a server does not. Time the
computer was asleep counts too: if it was too long, the first key or click
locks the app and does nothing else. Transfers and terminals keep running
behind the lock.

With the app lock on, **Unlock with Touch ID** (macOS), **Unlock with Windows
Hello** (Windows) or **Unlock with fingerprint or face** (Android) lets
biometrics open later locks. Where the device cannot show a prompt, the row
says why (no sensor, nothing enrolled, Windows Hello not set up or a Remote
Desktop session, or Linux, which has no standard prompt).

- After every start of the app, type the passphrase once. Only after that
  does the lock screen show an **Unlock with …** button, and prompt by itself
  when the window has focus. The passphrase field is always there too.
- Turning it on needs the passphrase and one successful check; turning it off
  needs nothing.
- **Also accept the device PIN or password** (Android and macOS) needs the
  passphrase to allow it. Windows Hello always accepts its PIN.
- Adding a fingerprint or face on Android or macOS turns biometric unlock
  off, and so does changing the app passphrase; turn it on again with the
  passphrase.

The app lock keeps people at your unlocked computer out of the app; it does
not encrypt anything. The fingerprint, face or Hello check is done by your
system, and no biometric data reaches the app.

### The window

On Windows, Linux and macOS the app draws its own window frame. The top
bar is the title bar: drag it to move the window, and double-click empty
space in it to maximize or restore. The minimize, maximize and close
buttons sit at its right end (on macOS, the coloured buttons sit at its
left end, and the green one enters full screen). The window's edges still
resize it.

If you prefer your system's title bar and buttons, choose
**Settings → Appearance → Title bar → System**.

While the app starts, the window shows its logo; the app fades in as soon
as it is ready. Closing the window takes it off the screen at once: servers
are told that your connections are ending, and the app does not wait for
their answer.

## Updates

The app from Google Play is updated by Google Play and has none of the
following.

The app checks GitHub for a new version about once a day, and shows a banner
when there is one:

- **Install update** downloads the new version, checks it against the release's
  `SHA256SUMS`, and installs it. The app restarts into the new version (on
  Android, you confirm the installation).
- **What's new** opens the release notes.
- **Later** hides the banner until the next check; **Skip this version** hides
  it until a newer version comes out.

Settings → About has **Check now**, and a switch to turn update checks off.
With checks off, the app never connects to anything you didn't ask it to.

If the app can't install the update itself (for example, a copy you built
yourself), the button says **Download update** and opens the release page
instead.

## Android

<img src="screenshots/phone-terminal.png" alt="A terminal on Android" width="280">

- A row of extra keys above the keyboard: <kbd>Esc</kbd>, <kbd>Tab</kbd>,
  <kbd>Ctrl</kbd>, <kbd>Alt</kbd>, arrows and more. <kbd>Ctrl</kbd> and
  <kbd>Alt</kbd> stay pressed for the next key.
- Sessions stay connected in the background, with a notification you can use
  to disconnect everything (**Disconnect all**). That also stops attempts to
  reconnect interrupted transfers, which then wait for you. Android may still
  close sessions after a long time with the screen off; the app reconnects
  when you come back.
- Import keys and OpenSSH config files from your Downloads folder or any
  document provider. Downloaded files go to **Phone files** in the SFTP browser.
- The app is excluded from Google's cloud backup, so your servers aren't
  copied off the phone. Use the encrypted export instead.
- Unlock the app lock with your fingerprint or face, after typing the
  passphrase once per start (see [App lock and biometric unlock](#app-lock-and-biometric-unlock)).
- Telnet works on Android. Serial ports, cloud import, Ansible, launch links,
  agent forwarding and security keys need a desktop computer.

## Keyboard shortcuts

On a Mac, read <kbd>⌘</kbd> for <kbd>Ctrl</kbd>+<kbd>Shift</kbd>, unless the
table says otherwise.

| Action | Windows and Linux |
| --- | --- |
| Command palette | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>K</kbd>, or <kbd>Ctrl</kbd>+<kbd>K</kbd> outside a terminal |
| Quick connect | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>O</kbd> |
| New connection | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>N</kbd> |
| New tab on the same connection | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>T</kbd> |
| Close pane | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>W</kbd> |
| Split right | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>D</kbd> |
| Split down | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>E</kbd> (Mac: <kbd>⌘</kbd>+<kbd>Shift</kbd>+<kbd>D</kbd>) |
| Next / previous tab | <kbd>Ctrl</kbd>+<kbd>Tab</kbd> / <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>Tab</kbd> (Mac: <kbd>⌃</kbd>+<kbd>Tab</kbd> / <kbd>⌃</kbd>+<kbd>⇧</kbd>+<kbd>Tab</kbd>) |
| Go to tab 1 to 9 | <kbd>Ctrl</kbd>+<kbd>1</kbd> to <kbd>Ctrl</kbd>+<kbd>9</kbd> (Mac: <kbd>⌘</kbd>+<kbd>1</kbd> to <kbd>⌘</kbd>+<kbd>9</kbd>) |
| Next / previous pane | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>]</kbd> / <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>[</kbd> |
| Find in terminal | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>F</kbd> |
| Copy / paste / select all (terminal) | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>C</kbd> / <kbd>V</kbd> / <kbd>A</kbd> |
| Select text with the keyboard | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>M</kbd> (Mac: <kbd>⌘</kbd>+<kbd>Shift</kbd>+<kbd>M</kbd>) |
| Copy the last command's output | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>Y</kbd> (Mac: <kbd>⌘</kbd>+<kbd>Shift</kbd>+<kbd>Y</kbd>) |
| Scroll a page | <kbd>Shift</kbd>+<kbd>Page Up</kbd> / <kbd>Shift</kbd>+<kbd>Page Down</kbd> |
| Clear terminal | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>L</kbd> (Mac: <kbd>⌘</kbd>+<kbd>Shift</kbd>+<kbd>K</kbd>) |
| Reconnect | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>R</kbd> |
| Zoom in / out / reset | <kbd>Ctrl</kbd>+<kbd>=</kbd> / <kbd>Ctrl</kbd>+<kbd>-</kbd> / <kbd>Ctrl</kbd>+<kbd>0</kbd> (Mac: <kbd>⌘</kbd>) |
| Full-screen terminal | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>Enter</kbd> (Mac: <kbd>⌘</kbd>+<kbd>Shift</kbd>+<kbd>Return</kbd>) |
| Full screen | <kbd>F11</kbd> (Mac: <kbd>⌃</kbd>+<kbd>⌘</kbd>+<kbd>F</kbd>) |
| Toggle sidebar | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>B</kbd> |
| Settings | <kbd>Ctrl</kbd>+<kbd>,</kbd> (Mac: <kbd>⌘</kbd>+<kbd>,</kbd>) |
| This list | <kbd>Ctrl</kbd>+<kbd>Shift</kbd>+<kbd>F1</kbd> (Mac: <kbd>⌘</kbd>+<kbd>/</kbd>) |
| Lock the app, settings of this terminal | From the command palette |

### In the file browser

On a Mac, read <kbd>⌘</kbd> for <kbd>Ctrl</kbd>.

| Action | Keys |
| --- | --- |
| Move / extend the selection | Arrows, <kbd>Page Up</kbd>, <kbd>Page Down</kbd>, <kbd>Home</kbd>, <kbd>End</kbd> / the same with <kbd>Shift</kbd> |
| Open a folder, preview a file | <kbd>Enter</kbd> |
| Up one folder | <kbd>Backspace</kbd> or <kbd>Alt</kbd>+<kbd>↑</kbd> |
| Back / forward | <kbd>Alt</kbd>+<kbd>←</kbd> / <kbd>Alt</kbd>+<kbd>→</kbd> |
| Rename | <kbd>F2</kbd> |
| Edit a text file | <kbd>F4</kbd> |
| Refresh | <kbd>F5</kbd> |
| Delete | <kbd>Delete</kbd> (Mac: also <kbd>⌘</kbd>+<kbd>Backspace</kbd>) |
| Select all | <kbd>Ctrl</kbd>+<kbd>A</kbd> |
| Filter this folder | <kbd>Ctrl</kbd>+<kbd>F</kbd> |
| Type a path | <kbd>Ctrl</kbd>+<kbd>L</kbd> |
| Clear the selection, then the filter | <kbd>Esc</kbd> |

### In the text editor and the transfer list

| Action | Keys |
| --- | --- |
| Save | <kbd>Ctrl</kbd>+<kbd>S</kbd> (Mac: <kbd>⌘</kbd>+<kbd>S</kbd>) |
| Find / next / previous match | <kbd>Ctrl</kbd>+<kbd>F</kbd> (Mac: <kbd>⌘</kbd>+<kbd>F</kbd>) / <kbd>F3</kbd> / <kbd>Shift</kbd>+<kbd>F3</kbd> |
| Leave the text with the keyboard | <kbd>Shift</kbd>+<kbd>Tab</kbd> |
| Details of a transfer | <kbd>Enter</kbd> or <kbd>Space</kbd> |
| Move a waiting transfer | <kbd>Alt</kbd>+<kbd>↑</kbd> / <kbd>Alt</kbd>+<kbd>↓</kbd> |

Settings → Keyboard shortcuts shows the same list for your system.

## Where your data is kept

| What | Where |
| --- | --- |
| Connections, groups, snippets, tunnels, known hosts, history, settings | A SQLite database in the app's data folder. Settings → Backup & data shows its exact path |
| Passwords, private keys, passphrases, proxy passwords, secret variables, the command history key | Your system's credential store only: the macOS Keychain, the Secret Service on Linux (GNOME Keyring, KWallet, KeePassXC), Android storage encrypted with a key in Android's Keystore, or on Windows a file in the app's data folder encrypted with DPAPI for your Windows account |
| The transfer list | In the database: names, paths and servers, the last 200 finished ones and all that can still go on, until you clear them |
| Partial copies of unfinished transfers | Beside the destination of each, named `….handulink-part` |
| Command history (when turned on) | Encrypted, in the database; never in the backups or exports you make (the app's own safety copies of the database keep it, encrypted) |
| Log files | `logs/` next to the database, at most 3 files of 1 MB, with secrets removed. Settings → Diagnostics turns them off or deletes them |
| Update downloads | A new private folder (`handu-link-update-…`) in the system's temporary folder (on Android, the app's cache); earlier ones are removed before each download |

Uninstalling the app removes the program. To remove your data too, delete the
data folder shown in Settings → Backup & data, and the app's entries in your
credential store (they are named `io.github.hhandoo.handu_connection_manager`;
on Windows they are in the data folder). [PRIVACY.md](../PRIVACY.md) has the
full list, with how long each kind of record is kept.
