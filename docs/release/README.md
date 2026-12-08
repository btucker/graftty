# Releasing Graftty

Graftty is distributed as a Homebrew Cask from the personal tap
[`btucker/homebrew-graftty`](https://github.com/btucker/homebrew-graftty).
The `.github/workflows/release.yml` workflow handles per-release work:
it builds the bundle, signs it with the **Developer ID Application:
Quotably, LLC (67APXH3J92)** identity (hardened runtime + entitlements),
notarizes it via `xcrun notarytool`, staples the ticket, zips the
result, attaches the zip to a GitHub release, and pushes a
version and SHA-256 bump to the tap for stable releases.

The release workflow opens a `release/appcast-v*` PR for Sparkle. When the
release bump changes only `appcast.xml`, CI checks that it prepends one
entry and preserves the published feed history byte for byte. The required
`verify-web` check downloads the GitHub release ZIP and verifies its digest,
Sparkle signature, and bundle metadata. Other PRs run the full CI suite.
GitHub may require a maintainer to approve the bot-created PR's workflow run.

## One-time setup

These steps need to happen once, by hand, before the first tagged
release will succeed.

### 1. Create the tap repository

Create an empty public repository on GitHub named exactly
`btucker/homebrew-graftty`. The `homebrew-` prefix is what makes
`brew tap btucker/graftty` resolvable by the short name.

### 2. Create a Personal Access Token for cross-repo writes

Go to GitHub → Settings → Developer settings → Personal access tokens
→ Fine-grained tokens → Generate new token.

- Name: `graftty-release-bot` (any name; this is just a label)
- Expiration: 1 year (renew as needed)
- Repository access: Only select repositories → `btucker/homebrew-graftty`
- Repository permissions: **Contents: Read and write**
- (Leave all other permissions at "no access".)

Copy the generated token. Then on `btucker/graftty` go to Settings →
Secrets and variables → Actions → New repository secret. Name it
**`HOMEBREW_TAP_TOKEN`** and paste the token value.

### 3. Bootstrap the tap with the initial cask file

Copy `docs/release/Casks/graftty.rb` from this repo into the tap
repo at the same path:

```bash
cd /tmp
git clone git@github.com:btucker/homebrew-graftty.git
mkdir -p homebrew-graftty/Casks
cp /path/to/graftty/docs/release/Casks/graftty.rb homebrew-graftty/Casks/graftty.rb
cd homebrew-graftty
git add Casks/graftty.rb
git commit -m "Initial cask"
git push
```

The `version "0.0.0"` and zero-filled `sha256` are placeholders; the
release workflow rewrites both on the first real release.

### 4. Generate the Sparkle EdDSA keypair

Sparkle verifies every update download against a public key baked into
the app bundle. The private half signs release zips in CI.

```bash
brew install --cask sparkle          # one-time; installs generate_keys + sign_update
generate_keys                        # stores the keypair in the Keychain
generate_keys -p                     # prints the base64 public key
generate_keys -x ~/sparkle-private.key  # exports the private key to a file
```

**Wire the public key into CI.** On GitHub, go to Settings → Secrets
and variables → Actions → New repository secret. Name it
`SPARKLE_PUBLIC_ED_KEY`. The value is the output of `generate_keys -p`.
`scripts/bundle.sh` requires this value for release builds. Local debug
builds omit both `SUPublicEDKey` and the production `SUFeedURL` unless
those values are explicitly set in the environment.
If the production signing key changes, update the trusted public key in
`scripts/ci/release_appcast.py` as part of the rotation.

**Wire the private key into CI.** On GitHub, add another Actions secret
and variables → Actions → New repository secret. Name it
`SPARKLE_ED_PRIVATE_KEY`. The value is the contents of
`~/sparkle-private.key` (one base64 line).

**Guard the private key.** After setting the GitHub secret, back the
file up somewhere safe (password manager, offline drive) and then shred
it from the working copy:

```bash
rm -P ~/sparkle-private.key
```

Losing both the Keychain copy and the backup means every user has to
manually re-download a new build — there is no recovery path.

### 5. Flip `auto_updates true` in the tap

The release workflow only rewrites `version` and `sha256` in the tap's
copy of `Casks/graftty.rb`. Adding the `auto_updates true` stanza is a
one-time manual sync:

```bash
cd /tmp/homebrew-graftty   # or wherever your checkout lives
git pull
# Edit Casks/graftty.rb to add  `auto_updates true`  after the sha256 line.
git add Casks/graftty.rb
git commit -m "cask: declare auto_updates true (Sparkle owns updates)"
git push
```

Once this lands, `brew upgrade --cask graftty` on a machine with an
up-to-date Sparkle-installed build becomes a no-op instead of
reinstalling a possibly-older cask version.

### Keeping the cask in sync

The release workflow only rewrites the `version` and `sha256` lines in
the tap's `Casks/graftty.rb` — every other stanza (`url`, `app`,
`binary`, `zap`, `caveats`, etc.) is the copy you bootstrapped above.
If you change any of those stanzas in this repo's
`docs/release/Casks/graftty.rb`, you must manually re-sync that change
into the tap repo. The workflow will not propagate it on the next
release.

## Cutting a release

Once setup is complete:

```bash
git tag v0.1.0
git push origin v0.1.0
```

Watch GitHub Actions on `btucker/graftty`. The `release` workflow
will build, sign, zip, publish, and bump the cask. Within a few
minutes:

```bash
brew tap btucker/graftty        # one-time per machine
brew install --cask graftty
graftty --help
```

## Cutting a prerelease

Add a SemVer suffix to publish a prerelease:

```bash
git tag v0.6.0-beta.1
git push origin v0.6.0-beta.1
```

The workflow marks the GitHub release as a prerelease and adds the update to
Sparkle's `prerelease` channel in the shared `appcast.xml`. It does not update
the Homebrew cask.

To receive the build, open Graftty Settings, select **General**, and enable
**Receive pre-release updates**. The subscription also receives stable
updates. It stays enabled after a stable update so the installation receives
the next prerelease.

The workflow derives `CFBundleVersion` and `sparkle:version` from
`GITHUB_RUN_NUMBER` and `GITHUB_RUN_ATTEMPT`. A rerun gets a new internal
version, so its appcast signature matches the replacement zip. The workflow
uses the tag value, such as `0.6.0-beta.1`, for `CFBundleShortVersionString`
and `sparkle:shortVersionString`, and rejects tags that are not valid SemVer.

Publish releases in increasing SemVer order, even across stable and
prerelease channels. Internal build versions follow publication order, so a
lower maintenance version published after a higher prerelease could otherwise
look like an update to prerelease subscribers. Do not reuse a tag for a
different release.

## Signing + notarization secrets

Five GitHub Actions secrets feed the signing and notarization steps.
They live on `btucker/graftty` → Settings → Secrets and variables →
Actions.

| Secret | Source |
|---|---|
| `DEVELOPER_ID_APPLICATION_P12_BASE64` | `base64 -i devid.p12 -o -` of the `.p12` exported from Keychain Access → My Certificates → right-click *Developer ID Application: Quotably, LLC (67APXH3J92)* → Export. |
| `DEVELOPER_ID_APPLICATION_P12_PASSWORD` | The password set during the `.p12` export (may be empty). |
| `APP_STORE_CONNECT_API_KEY_BASE64` | `base64 -i AuthKey_<keyid>.p8 -o -` of the `.p8` downloaded once from App Store Connect → Users and Access → Integrations → Team Keys → "+". The key needs the **Developer** access role (or higher). |
| `APP_STORE_CONNECT_API_KEY_ID` | The 10-character Key ID shown in the Team Keys row (e.g., `33N7N2TR65`). |
| `APP_STORE_CONNECT_API_KEY_ISSUER` | The UUID at the top of the Team Keys page (one per team). |

The `Developer ID Application` certificate expires roughly every 9
months. When it does, re-export the new `.p12` from Keychain and
re-push the `DEVELOPER_ID_APPLICATION_P12_BASE64` secret — no other
configuration changes.

Local builds of `scripts/bundle.sh` still ad-hoc sign by default
(`CODESIGN_IDENTITY=-`). To sign locally with the real identity for
testing, set the env var:

```bash
CODESIGN_IDENTITY="Developer ID Application: Quotably, LLC (67APXH3J92)" \
  CONFIGURATION=release \
  GRAFTTY_VERSION=0.0.0-local \
  GRAFTTY_BUILD_VERSION=100.0.0 \
  SPARKLE_PUBLIC_ED_KEY="…" \
  ./scripts/bundle.sh
```

The identity must be in your login keychain (you'll already have it
if you can export the `.p12`).
