<h1 align="center">DNSBar</h1>
<p align="center">A DNS cache and split-DNS resolver that lives in the macOS menu bar.</p>
<p align="center">
  <a href="https://github.com/Alg0rhythm6/DNSBar/actions/workflows/ci.yml"><img src="https://github.com/Alg0rhythm6/DNSBar/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT license"></a>
</p>
<p align="center">English | <a href="README.zh-CN.md">简体中文</a></p>

DNSBar answers DNS queries on `127.0.0.1:53`, keeps the results in a local cache, and can manage the system DNS setting for you. It is written in Swift and has no third-party dependencies.

## Features

- **Fast upstreams**: queries all configured servers at once over DoH, UDP or TCP and uses the first valid answer.
- **Persistent cache**: up to 1,000,000 entries, a configurable minimum TTL, optional use of expired entries while refreshing, and snapshots that survive restarts.
- **Split DNS**: the active profile sends internal domains to the network's DNS. A manually selected profile takes priority. For the same Wi-Fi name, a matching search domain takes precedence over a name-only rule. Ties follow profile order. If the Wi-Fi name is unavailable and several profiles share the matching search domain, the other candidates' internal domains also stay with the network's DNS.
- **Background refresh**: refreshes the domains you use often before they expire. All networks share the history of public domains; internal domains are kept separately and refreshed only on their own network. When the cache is full, only existing entries are refreshed.
- **Wi-Fi login pages**: `captive.apple.com` always goes to the current network's DNS. "Pause 5 min" sends every query there when a login page doesn't open.
- **Safe takeover**: the original DNS setting is saved before it is changed, and restored when you quit, turn it off, or the app crashes.
- English and Simplified Chinese interface.

## Requirements

- macOS 27 or later
- Xcode 27 to build
- An Apple Development or Developer ID certificate. The privileged helper only accepts an app signed by the same team.

## Download

The `.dmg` on the [Releases](https://github.com/Alg0rhythm6/DNSBar/releases) page is built by GitHub Actions without a developer certificate and is not notarized. Check it against the `.sha256` file, then drag DNSBar to Applications.

**To open it**, remove the download mark, which skips the macOS check for this app:

```sh
xattr -dr com.apple.quarantine /Applications/DNSBar.app
```

As downloaded, it **can't manage the system DNS**. You can only look at the app and use the local test port.

**To get full use**, also sign it with your own Apple Development certificate (create one in Xcode's account settings) before opening it:

```sh
codesign -f -o runtime --preserve-metadata=identifier,entitlements -s "Apple Development" /Applications/DNSBar.app/Contents/MacOS/DNSBarHelper /Applications/DNSBar.app
```

If `codesign` says the name is ambiguous, run `security find-identity -v -p codesigning` and use the 40-character ID instead. Don't share the re-signed app: its signature contains your personal details.

## Build and install

```sh
git clone https://github.com/Alg0rhythm6/DNSBar.git
cd DNSBar
./build.sh
ditto build/DNSBar.app /Applications/DNSBar.app
open /Applications/DNSBar.app
```

`build.sh` uses the first suitable certificate it finds. Set `SIGN_IDENTITY` to choose another one. With `SIGN_IDENTITY=-` the app builds without a certificate, but it can't manage the system DNS.

The first time you turn on system DNS management, macOS asks you to allow the background helper in System Settings.

## Test

```sh
swift test
swift test --sanitize=thread
dig @127.0.0.1 example.com            # while DNSBar manages the system DNS
dig @127.0.0.1 -p 1053 example.com    # with "local test port" turned on in Settings
```

If `swift test` can't find the Testing module, point it at Xcode: `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`.

## How it works

| Path | Purpose |
|---|---|
| `Sources/DNSCore` | DNS messages, cache, upstream racing, routing, UDP/TCP server |
| `Sources/DNSBar` | Menu bar and Settings; runs as the current user, not sandboxed |
| `Sources/DNSBarHelper` | Root helper; only opens port 53 and changes or restores the system DNS |
| `Sources/HelperShared` | Code shared by the app and the helper, including backup and restore |
| `Sources/Localization` | `tr("中文", "English")`; every string has both languages |

- Clients are given a TTL of at most 60 seconds by default; you can change this limit (1–86400 seconds) in Settings. macOS has its own cache, and a long TTL there delays the effect of clearing, refreshing or pausing. Answers DNSBar doesn't cache itself, such as those given while paused, local network names and `captive.apple.com`, never exceed 60 seconds. DNSBar itself keeps entries for the configured time.
- If a domain has only IPv4 or only IPv6 addresses, DNSBar applies the minimum TTL to the missing address family independently of the “No address” setting. Any extension ends when the available address expires. Other negative answers follow the upstream TTL by default. You can set separate minimums for missing addresses, other missing record types and nonexistent domains. Answers reached through an alias (CNAME) are treated the same way if both address types lead to the same target. Negative answers without a lifetime are never cached.
- When the minimum TTL extends a response that the upstream marked authenticated (AD), DNSBar removes the mark. Stale replies never carry AD.
- Local names (`printer`, `*.local`, `*.lan`, `*.internal`, `*.home.arpa` and similar) and reverse lookups of private addresses go only to the current network's DNS and are never cached. Internal domains in a profile follow that profile.
- Failures are not cached while the Mac has no network.
- Removing a profile also deletes its cache and internal domain history.
- If you add DNS addresses while DNSBar manages the system DNS, restoring removes only `127.0.0.1` and keeps the addresses you added.
- If a network change interrupts a query routed to an internal DNS server, DNSBar retries only on another matching internal route. Without one, it returns `SERVFAIL`. New requests follow the current network's rules.
- Shortening the failure cache lifetime also caps existing and restored `SERVFAIL` entries, measured from when they were first stored.
- DNSBar keeps the original DNS settings in `/Library/Application Support/DNSBar/dns-backup.json` until restoration succeeds or another program changes the addresses. For older backups without a service ID, automatic recovery requires a service name that is unique across network locations. Otherwise DNSBar keeps the backup for manual verification.
- Queries with ECS, the CD flag or no recursion are forwarded without caching.
- The host name of a DoH server is looked up through the network's DNS, or through a plain DNS server that you set. That lookup is not encrypted.

## Privacy

DNSBar has no telemetry. Your settings, cache and list of frequently used domains stay in `~/Library/Application Support/DNSBar`, and the cache and history files are readable only by you. Queries go to the upstream servers you configure (Cloudflare and Google by default) or to your network's DNS. Location access is optional and only used to read the Wi-Fi name.

## Contributing

Issues and pull requests are welcome. Please add a test for each bug fix, and provide both languages for new interface text. Code comments are in Chinese. For security problems, see [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
