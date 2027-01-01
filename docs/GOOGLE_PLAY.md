# Publishing on Google Play

Google Play gets its own build of the Android app. It is the same app with
the same data and the same app ID, but without the in-app updater, because
Google Play allows an app to be updated only by Google Play.

| | GitHub APK | Google Play build |
| --- | --- | --- |
| File | `handu-link-<version>-android.apk` | `handu-link-<version>-google-play.aab` |
| Updates | The app asks GitHub and offers them | Google Play |
| Permission to install apps | Yes, for its own updates | No |
| Asks GitHub for releases | About once a day, can be turned off | Never |
| App ID | `io.github.hhandoo.handu_connection_manager` | The same |

The app ID can never change once the app is on Google Play.

## Getting the file

**From a release.** Every release run on `main` builds it, signed with the
release key. Open **Actions → Release**, the run of that version, then
**Artifacts → google-play**. GitHub gives a ZIP with the `.aab` in it, and
deletes it after 90 days by default. It is not on the Releases page, because
phones cannot install an `.aab`.

**On your computer**, with the Android SDK and the signing key set up
(`tool/setup_android_signing.sh`):

```bash
tool/build_android.sh play
```

```bash
REQUIRE_RELEASE_KEY=1 tool/package_play.sh
```

Before you build, set `version:` in `pubspec.yaml` higher than every version
already on Google Play; releases do this by themselves. The second command
refuses a bundle that can install apps, or that is not
signed with the release key. The file is in `dist-play/`.

Google Play accepts each version once. Every upload, even to a test, needs a
new version number; each release has one. The part after a hyphen does not
count: `1.0.0-beta.1`, `1.0.0-beta.2` and `1.0.0` are the same version to
Google Play, so upload only one of them.

## In Play Console

1. Create the app: name `handuLINK`, type *App*, *Free*.
2. Before the first upload to open testing or production, choose the app
   signing key: **use your existing key**, `~/handu-android-signing/release.p12`,
   alias `handu-connection-manager`. Play Console gives a tool that encrypts
   it for the upload. With the same key, a phone that has the GitHub APK can
   change to the Google Play version and keep its data. With a key that Google
   makes, people would have to uninstall first and would lose it.
3. Upload the `.aab` to a closed test and fill in the forms below.
4. A personal account made after 13 November 2023 needs 12 testers who stay
   in the closed test for 14 days in a row before it can ask for production.

## Store listing

**App name** (at most 30 characters)

> handuLINK: SSH & SFTP

**Short description** (at most 80 characters)

> SSH terminal and SFTP file transfers. No account, no ads, no tracking.

**Full description** (at most 4,000 characters)

> handuLINK is an SSH terminal and file transfer app for people who look after
> servers.
>
> TERMINAL
> • Several sessions in tabs, with an extra key row for Ctrl, Alt, Tab and arrows
> • Sign in with a password or a private key, also through jump hosts
> • Saved commands (snippets)
> • Sessions stay connected while you use another app
>
> FILES
> • Browse a server over SFTP; upload, download, rename and delete
> • Pause a transfer and go on later; after a lost connection it continues from where it stopped
> • The size of every copy is checked; you can turn on a SHA-256 check too, where the server can compute it
>
> MORE
> • Port forwarding: local, remote and SOCKS
> • Organise connections in groups, and import your SSH config
> • A simple server monitor
>
> SECURITY AND PRIVACY
> • The app checks each server's host key and warns you when it has changed
> • Passwords and keys are encrypted with a key held in the Android Keystore
> • Optional app lock with a passphrase or your fingerprint
> • No account, no ads, no analytics. The developer receives nothing about you
>
> handuLINK is open source under the Apache License 2.0.
>
> You need your own server, or permission to use one.

**Category** Tools. **Privacy policy**
`https://github.com/hhandoo/handu-link/blob/main/PRIVACY.md`

**Contact email** is public. Use an address you are happy to show; the
project does not choose one for you.

**Pictures.** The icon is `assets/branding/logo.png` (512 × 512). Two phone
screenshots are in `docs/screenshots/` (`phone-connections.png`,
`phone-terminal.png`), saved without transparency, as Google asks. Still to make: a feature graphic, and more screenshots,
for example of the file browser and transfers.

## App content forms

These are drafts from what the app does. You answer to Google for them, so read
them before you send them.

**Data safety.** Suggested answer to "does your app collect or share user
data": **No**. Read [Google's definitions](https://support.google.com/googleplay/android-developer/answer/10787469)
first, because this is your statement. The facts:

- The developer receives nothing. The app talks only to servers that the user
  chose; [PRIVACY.md](../PRIVACY.md) has the detail.
- Google calls it *collecting* when data leaves the phone, even if the developer
  never sees it. It makes an exception for data that only the sender and the
  receiver can read. SSH and SFTP to the user's own server fit that.
- **Open point:** Telnet endpoints and `http://` checks, which the user has to
  add, are not encrypted, so that exception does not cover them. Google's page
  does not say how it sees a server the user chose. If you are not sure, ask
  Google's support before you answer.

**Ads** No. **Account** None in the app. **News, health, finance, government**
No. **Target age** 18 and over. **Content rating**: a utility, with no
user-generated content shared between users.

**App access.** The app opens without a login, but reviewers can see most of
it only with a server. Give them a test server with a login made for this,
with no rights and nothing on it, and delete it after the review. Never give
a real server.

**Foreground service, type *special use*.** Google asks what it is for, why no
other type fits, and for a video.

> The user opens an SSH terminal, a file transfer or a port forward to their
> own server. The service keeps that connection open while another app is in
> front, for example to look up a password or read documentation. If it stopped,
> the session would drop and running commands and transfers would be cut off.
> It runs only while a connection that the user opened, or told the app to
> reopen, is open or reconnecting (SSH, SFTP or Telnet). Its notification names
> the servers, or the first two and how many more, and has "Disconnect all".
> The app asks for permission to show notifications. The service ends with the
> last connection.
>
> No other type fits: the work is an interactive network session with no fixed
> end. "Data sync" has a time limit and covers only transfers, and "connected
> device" and "remote messaging" are for other uses.

The video, about 30 seconds: open the app, connect to a server, allow
notifications, start a command that keeps printing, go to the home screen, open the notification,
return to the app to show that the command still runs, then press
**Disconnect all**.

**Encryption.** The app uses standard encryption (SSH, TLS, AES) and its source
is public. Google asks you to confirm that the app follows United States export
law. Nobody has given a legal opinion on that for this project.

## Each later version

1. Merge to `main`, wait for the release, download **google-play** from that
   run.
2. Upload it in Play Console and paste the changes from `CHANGELOG.md`.
