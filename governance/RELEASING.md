# How to Release Puma

Scripts live in `.agents/skills/releasing-puma/scripts/` on `main`. Run them from a `main` checkout, even for a stable release; they need git, Ruby and Docker. Release several series newest first (8.x before 7.x).

## Prepare

1. **Plan.** Choose the base: `main` for a major or minor release, `<major>-<minor>-stable` for a patch release on an existing stable line (for example, `7.2.3` from `7-2-stable`). Fetch it and check that CI on its tip passes. Compare with the previous stable release on the target line and choose the highest bump required by [Puma's versioning policy](../docs/versioning.md). List the fixes to ship as commits on `main`, oldest first. A fix that isn't on `main` yet goes to `main` first.
   - In the release PR, explain any compatibility changes, who is affected and why the version fits. Cite the applicable HTTP or Rack requirement for conformance fixes. For incompatible hardening, explain why the security benefit outweighs the impact on legitimate users. Include migration advice in the release notes.
   - A prerelease of a minor or major release is `X.Y.Z.preN` from `main`, and follows the same steps. Its GitHub release is marked as a prerelease and never latest.
1. **Backport (patch releases).** On a branch named `release-vX.Y.Z` from the stable branch, `git cherry-pick -x` each commit. Resolve conflicts so behavior matches `main`, and port each commit's tests. Skip a commit only when the code it fixes doesn't exist on the branch.
1. **Release commit.** On `release-vX.Y.Z`, one commit titled `Release vX.Y.Z` that updates `lib/puma/const.rb`.
   - Minor and major releases also set the codename; see [the Namer](#the-namer).
   - Major releases also update `SECURITY.md` and add a `docs/upgrading/X.0-Upgrade.md` upgrade guide.
1. **PR.** Open a PR from `release-vX.Y.Z` into the base. The `Release Checks` workflow checks the version and codename (and, for major releases, `SECURITY.md` and the upgrade guide). **STOP** until at least one human has reviewed it and CI has finished.

## Publish

1. Merge the PR.
1. Sign the merge commit's tag, check it and push it: `git tag -s vX.Y.Z -m "Release vX.Y.Z" <merge commit>`, `git tag -v vX.Y.Z`, `git push origin vX.Y.Z`.
1. `build-gems vX.Y.Z` builds both gems from the tag in pinned `linux/amd64` Docker images, checks every packaged file against the tag, and writes `SHA256SUMS`. Builds are byte-identical on any machine. The images are pinned to their `linux/amd64` manifests, because the JDK build differs between architectures; arm64 hosts run them under emulation. The `build-gems` workflow runs the same script on the tag push; its job summary's `SHA256SUMS` must equal yours.
1. `GEM_HOST_API_KEY=<key> push-gems vX.Y.Z tmp/release/build-<sha>/pkg/*.gem` refuses unless the tag is signed, is on GitHub, and every gem matches it. Then it asks for one OTP and pushes every gem.
1. Run the `release` workflow with input `tag: vX.Y.Z` (a tag cut from `main` also starts it on push). It builds both gems from the tag and creates a draft GitHub release with auto-generated notes and both gems attached (or updates an existing draft without overwriting its notes). Edit the draft release notes to follow the [release notes format](#release-notes-format) below. Run the workflow again after `push-gems`: when RubyGems has both gems with the SHA256s of the tag build, it publishes the release, marks it latest only if it is the highest version, and triggers `puma/puma.io` (`puma-released`) to rebuild and deploy the docs site for that tag. It stops if RubyGems has different gems.
1. Verify that `https://rubygems.org/api/v1/versions/puma.json` lists both platforms with your SHA256s, and that the GitHub release assets match them.
1. **Patch releases:** if `VERSION` on `main` is in the released series, open a PR to `main` that sets it to the new version.

## Security releases

A release that carries fixes for unpublished advisories makes them public when its commits reach `puma/puma`. Finish review and testing in the advisory's private fork, with no public PR. Then publish each series in this order, so that the gems are on RubyGems before the source is public:

1. Sign the tag on the tip of `release-vX.Y.Z` and check it: `git tag -s vX.Y.Z -m "Release vX.Y.Z" <tip>`, `git tag -v vX.Y.Z`. Keep it local.
1. `build-gems vX.Y.Z` builds both gems from that commit.
1. `GEM_HOST_API_KEY=<key> push-gems --local-tag vX.Y.Z tmp/release/build-<sha>/pkg/*.gem` pushes the gems while the tag is only local. It still refuses unless the tag is signed and every gem matches it.
1. Fast-forward the stable branch to the tagged commit and push the tag: `git push origin <tip>:X-Y-stable vX.Y.Z`. The tagged commit is the one that was tested and built; there is no merge commit. The `build-gems` workflow runs on the tag push; its `SHA256SUMS` must equal yours.
1. Verify RubyGems as in [Publish](#publish), then publish the advisories.
1. Finish with the `release` workflow and the `VERSION` PR from [Publish](#publish), and open one PR per fix into `main`.

## The "Namer"

We usually let the leader of `git shortlog -s -n --no-merges <LAST_VERSION>..HEAD` name the release.

Tag this person on the new version PR and ask them to propose a codename.

## Release notes format

Write release notes directly in the draft GitHub release:

```markdown
* Security
  * One sentence describing the fix. ([GHSA-xxxx-xxxx-xxxx](https://github.com/puma/puma/security/advisories/GHSA-xxxx-xxxx-xxxx))

* Features
  * One sentence describing the change (#NNNN)

* Bugfixes
  * One sentence describing the fix (#NNNN)

* Performance
  * One sentence describing the change (#NNNN)
```

- `* Security` is only for fixes to vulnerabilities with an advisory, and always goes first. Hardening without an advisory goes in `* Security (Hardening)`, after `* Features`.
- Use only the groups the release needs, in the order above. Minor and major releases also use `* Breaking changes`, `* Refactor` and `* Docs`; copy the previous minor release's layout.
- One line per change, newest first, written for users: what changed in behavior, not how.
- List every PR that changed app or library code (`lib/`, `ext/`, `bin/`). PRs that only touch tests or CI are left out.
- Cite the PR on `main` (`#NNNN`, which GitHub auto-links) even when the stable branch received it through a backport PR.
- A security line cites its GHSA as a full link. Once a CVE is assigned, it goes beside the GHSA.

### Social preview and media

GitHub builds a release's Open Graph card (`og:image`, `1200×600`) by screenshotting the release title alongside the top of the Markdown body (a roughly `600×340` / `16:9` region on the bottom-left), and fills `og:description` from the leading text.

- **Hero banner first.** GitHub's Open Graph renderer does not wait for `<video>` attachments to decode, so leading with a video URL produces a grey loading spinner in link previews. When a release includes a video or hero art, place a static `16:9` PNG or JPEG banner as the first element in the release body so the Open Graph card renders it cleanly.
- **Leading summary line.** Place a short one-sentence summary right below the banner (or at the top when there is no banner) so `og:description` shows a real summary rather than an attachment filename.
- **Video poster frame.** GitHub's Markdown `<video>` player has no `poster` attribute and displays frame 0 before playback. Export a GitHub-specific `.mp4` with the hero banner prepended as frame 0 (one frame, with matching audio padding to keep sync), and keep the clean master `.mp4` separate for platforms that autoplay or accept a custom thumbnail (such as X and YouTube).
- **Publish before sharing.** Finalize the banner and summary in the release body before pasting the release URL into social platforms, since crawlers cache `og:image` on first fetch.
