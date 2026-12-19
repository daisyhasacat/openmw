# macOS packages from CI

The fork's GitLab project is on GitLab's free plan, which has no hosted macOS runners, so its macOS job is turned off
in `.gitlab-ci.yml`. The macOS package is built on GitHub instead, in a public mirror of the fork
(`github.com/daisyhasacat/openmw`), whose Apple Silicon runners are free for public repositories.

## What runs

`.github/workflows/metal-macos.yml` runs on `macos-26` (Apple Silicon):

1. `CI/before_install.macos.sh`: Homebrew tools, Qt, OpenMW's prebuilt vcpkg dependencies (tag in
   `CI/macos/deps_versions.sh`) and the Metal toolchain.
2. `CI/before_script.macos.sh -C` and `CI/macos/build.sh`: configure with ccache and build the `package` target, which
   makes `build/OpenMW-<label>-macOS-arm64.dmg` with OpenMW.app (game and launcher) and OpenMW-CS.app, both ad-hoc
   signed by `cmake/SignMacApplications.cmake`.
3. `components-tests`, built after packaging so that it stays out of the `.dmg`.
4. Checks on the mounted `.dmg`: the game, launcher, `openmw.metallib` and OpenMW-CS are there, both apps pass
   `codesign --verify --strict`, no library is linked from outside the bundle, and `openmw --version` runs with the
   downloaded dependencies moved away.
5. Publishing:
   - a push to `savespace` moves the `nightly` tag to the commit and replaces the `.dmg` of the **nightly** prerelease;
   - a pushed tag named `metal-*` (for example `metal-0.1`) creates a release with that name;
   - **Run workflow** on the Actions page builds any branch and keeps the `.dmg` only as a workflow artifact.

Every run also keeps its `.dmg` as a workflow artifact for 90 days. A newer push to the same branch cancels a run in
progress. ccache is kept in GitHub's cache, so builds after the first take a fraction of the full build time.

Upstream's own workflows (`push.yml`, `release.yml`) are disabled in the mirror's Actions settings, not in the files,
so that merges from upstream stay free of conflicts.

## Updating the mirror

GitHub builds what is pushed to it:

```sh
git push github savespace          # updates nightly
git tag metal-0.1 && git push github metal-0.1   # a release
```

To push to GitLab and GitHub at once, give the GitLab remote a second push URL:

```sh
git remote set-url --add --push daisy git@gitlab.com:daisyhasacat/openmw.git
git remote set-url --add --push daisy https://github.com/daisyhasacat/openmw.git
```

## Signing

The apps are ad-hoc signed, not notarized: that needs a paid Apple Developer Program membership and a Developer ID
Application certificate. On first launch macOS refuses to open the app; the release notes tell users to click
**Open Anyway** in System Settings → Privacy & Security, or to run
`xattr -dr com.apple.quarantine /Applications/OpenMW.app`.

SaveSpace cloud saves are not built in CI (`OPENMW_USE_SAVESPACE` stays off).
