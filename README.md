# AyuGram Desktop for Linux

GitHub Actions builds [AyuGram Desktop](https://github.com/AyuGram/AyuGramDesktop)
from source and publishes an AppImage and a tarball for x86-64 Linux.
These unofficial packages require glibc 2.28 or later, Pango, Cairo and GLib.

## Running AyuGram

Download either package and `SHA256SUMS` from the same release. Check the
download in that directory.

```sh
sha256sum --ignore-missing -c SHA256SUMS
```

* Make the **AppImage** executable with `chmod +x` and run it.
* Unpack the **tar.xz** archive and run `./AyuGram`. To add a menu entry
  for the current user, run `./install-desktop.sh` in the same directory.

## Automatic builds

Use `main` as the default branch. Enable GitHub Actions and allow it to
push to `main` and publish releases.

If you upload files through the GitHub website, keep the directory layout.
Actions restores a missing submodule from the commit in `VERSION.json`.
The next sync records it in Git. If the submodule already points to a
different commit, run **Sync AyuGram upstream** with the intended tag.

Before the first public build, obtain your own
[Telegram API credentials](https://core.telegram.org/api/obtaining_api_id).
Set both `TDESKTOP_API_ID` and `TDESKTOP_API_HASH` as repository secrets.
If you set only one, the build fails. If you set neither, the script uses
the defaults documented by AyuGram.

The [build workflow](.github/workflows/build-release.yml) publishes the
version in [VERSION.json](VERSION.json) on the first push to `main` and
when the build files change. Pull requests that change the build or its
tests run the build without publishing. For a manual test, clear `publish`
when you run the build workflow.

The [sync workflow](.github/workflows/sync-upstream.yml) checks for a new
stable release at 00:37 and 12:37 UTC. It updates the Git submodule and
`VERSION.json` together, then builds that commit. It also retries missing
or incomplete releases. To rebuild the same version, run the sync workflow
with `force_build` enabled.

GitHub [disables scheduled workflows][schedule] after 60 days of inactivity
in a public repository. You can enable them again under **Actions**.

[schedule]: https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#schedule

## Building locally

Use a Git checkout on x86-64 Linux with Bash, Git, Make, Python 3, Docker,
binutils, curl, tar and xz. The build fetches the submodules and uses the
Docker image specified in `VERSION.json`.

If your Git checkout has no submodule entry, run
`python3 scripts/upstream.py metadata --restore` to stage the pinned commit.

```sh
make check    # Check the scripts and run the tests
make all      # Build and package the version in VERSION.json
```

The packages and `SHA256SUMS` are in `output/`. To build the latest stable
release, run `make sync` before `make all`. To package an existing build in
`build/staging/`, run `make package`.

## License

The [build files](LICENSE) use the [GNU GPL, version 3](COPYING).
The [AyuGram Desktop license][upstream-license] includes an exception
for linking with OpenSSL.

[upstream-license]: https://github.com/AyuGram/AyuGramDesktop/blob/dev/LICENSE
