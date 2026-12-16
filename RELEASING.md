# Releasing Sturdy

Run these commands in `nix develop` from the repository root.

1. Set `@version` in `mix.exs` and move the entries under **Unreleased** into a
   versioned section in [CHANGELOG.md](CHANGELOG.md). Set ExDoc's
   `:source_ref` in `mix.exs` to `"v#{@version}"` for source links.
   For the first release, change the
   README's **Install** section to the Hex dependency, update the
   quickstart's setup steps, and add links to Hex and HexDocs. Point
   the README's API links to the release version on HexDocs. On subsequent
   releases, update the installation instructions and API links to match
   the release version.
2. Build and verify the release locally.

   ```sh
   just bootstrap deps
   just precommit
   mix kettlecorn.install
   just test-kettlecorn
   just docs test-package
   ```

   Open `doc/readme.html` and check that the quickstart appears without the
   README banner. The package test installs the unpacked archive
   as a dependency without Kettlecorn and runs the store contract.
3. Commit and push the release changes, then push the matching Git tag.
   For version 0.1.0:

   ```sh
   git tag -a v0.1.0 -m "Sturdy 0.1.0"
   git push origin v0.1.0
   ```
4. Wait for the tag's checks to pass. Sign in with `mix hex.user auth` if
   needed. Use `mix hex.publish --dry-run` to build and check the package
   locally, then publish the package and its docs with `mix hex.publish`.
   See the [Hex publishing guide](https://hex.pm/docs/publish).
5. Verify the release from a separate Mix project. Check the package page on
   Hex and the API reference and source links on HexDocs.

## Deploy the project website

Before the first push to `main`, set the publishing source to **GitHub
Actions** in the repository's **Settings → Pages**. The
[site workflow][site-workflow] publishes `site/` when its files or the
workflow change on `main`. If the first push already triggered a run before
Pages was configured, rerun the workflow from the Actions tab after setup.
Open the URL shown in the `github-pages` deployment and check that the page
and logo load.
See [Publishing with a custom GitHub Actions workflow](https://docs.github.com/en/pages/getting-started-with-github-pages/configuring-a-publishing-source-for-your-github-pages-site#publishing-with-a-custom-github-actions-workflow).

[site-workflow]: https://github.com/mjrusso/sturdy/blob/main/.github/workflows/site.yml
