# Assistant Browser Helper

Optional Node.js 22+ / Playwright 1.64.1 helper for the Pragtical Assistant
`web_search`, `web_fetch`, and `web_find` tools. Nothing in this directory executes
when HTTP mode is used. Page fetching uses the same project profile as searches,
returns bounded rendered text, and pauses for manual verification or origin
approval. It accepts only public HTTPS GET navigation, not arbitrary HTTP requests.

Chromium performs HTTPS requests and TLS itself. An authenticated loopback CONNECT
tunnel validates DNS answers and connects to a checked IP without decrypting or
replaying browser traffic. This also protects redirect and frame connections.
Browser-level response interception pauses unapproved top-level redirect origins
before they are followed. Google redirect lookups use Chromium too and stop
before contacting the result website. No user-agent or automation flags are hidden.
Visible mode avoids a headless-to-visible restart; persistent profiles retain
verification cookies across sessions. Neither setting guarantees CAPTCHA-free
access, and IP reputation/search-engine policies still apply.

## Manual Setup

Run these commands from this directory on Linux, macOS, or Windows (PowerShell):

```sh
npm ci --ignore-scripts
npx playwright install chromium
node main.mjs --check
```

Linux may require `npx playwright install-deps chromium`, run manually with the
privileges required by the host package manager. Do not disable the browser
sandbox to work around missing prerequisites. Enable browser search in Assistant
settings only after checking the runtime. A GUI session is required for visible
verification, but ordinary headless searches do not need a window.

## Tests

```sh
npm test
npm run test:browser
```

Unit tests cover URL/address policy, extraction normalization, and safe archive
handling. Integration tests launch real sandboxed Chromium against a synthetic
loopback fixture server. The fixture exception is passed directly to the service
by the test harness; production JSONL commands cannot enable it. These tests do
not contact search engines or solve real CAPTCHAs.

`node main.mjs` starts the version-1 JSONL protocol on stdin/stdout. Stderr is
diagnostic-only. Initialization advertises supported methods so old installations
report a repair/update error instead of hanging on page requests. The editor
controls initialization, bounded searches and page reads, manual
verification, extra-origin approval, cancellation, and shutdown. Browsing pages
never supply executable tool instructions. EOF closes owned contexts and profiles.
Headless helper idle shutdown occurs after two minutes without active requests.
A live visible browser is retained until the user closes it, the editor exits,
or another project/channel replaces it. Successful searches reuse a warm context
only for the same project, channel, and profile/mode policy. Search query starts
are spaced by a configurable minimum interval (three seconds by default), shared
across conversations. Cancellation wakes a delayed request immediately.

The helper always selects an explicit browser channel: `chromium` uses the full
bundled browser in both visible and new headless modes; `chrome` and `msedge`
require a separately installed stable browser. `--check --channel=chrome` checks
that choice without navigating to a website. Other channels are not accepted.
Blanket Playwright routing and global HTTP credentials are not used. Proxy
authentication is handled by the same CDP session as navigation checks and is
restricted to the local proxy origin; website authentication challenges never
receive those credentials. This avoids the fresh-profile stalls observed with
Playwright's proxy-auth handler and keeps browser caching enabled. Service workers
and WebSockets remain disabled for containment. Visible completed pages stay
displayed while idle instead of being cleared to about:blank; their scripts are
stopped before another request reuses the tab.
If headless mode was temporarily made visible for verification, the window is
minimized after completion and restored by the next Open Browser action. The
verified browser stays alive instead of restarting back into true headless mode.
Explicit visible mode is never automatically minimized.

## Managed Bundle Releases

`.github/workflows/browser-helper.yml` tests Linux, macOS, and Windows. Its
explicit publish action creates the versioned `browser-v1.0.0` release; ordinary
pushes and pull requests never publish assets. The initial matrix provides Linux
x64, macOS ARM64, and Windows x64 bundles. Other supported architectures can use
manual setup until their release runner/build is added and verified.

`build-bundle.mjs` packages the current Node executable, the helper and locked
runtime dependencies, and the browsers under `PLAYWRIGHT_BROWSERS_PATH`. It emits
a ZIP of regular files plus platform-specific SHA-256 metadata. The publish job
merges platform manifests only after all OS jobs pass. Existing versioned releases
must not be overwritten; increment versions, manifest URL, and bootstrap references
together for a new runtime release. Review dependency/security changes first.

The installer reads the release manifest over HTTPS from the plugin's repository,
restricts download redirects, verifies artifact hashes, and extracts into a private
staging version. Validation precedes activation; a failed update leaves the previous
active installation untouched. The manifest is trusted through the release's HTTPS
origin, not an independent code-signing system. Protect release publishing rights.

`bootstrap.cjs` is a generated, self-contained safe ZIP extractor shipped with the
plugin so a downloaded runtime can unpack dependencies without global npm packages.
Regenerate it after changing `install.mjs` or locked extraction dependencies:

```sh
npm run build:bootstrap
```

Review and include both generated `bootstrap.cjs` and `bootstrap.LICENSE`. Normal
manual setup does not need esbuild lifecycle scripts. Extraction rejects links,
special files, unsafe names, case-insensitive duplicates, and excessive expansion.
Profile reset uses Node's symlink-safe removal, never recursive shell commands.

No managed assets are available until that release is actually published. The
editor reports missing assets and keeps manual installation instructions available.
macOS/Windows GUI checks and a browser-less editor startup check remain release
requirements beyond the helper CI matrix; report unverified checks explicitly.
