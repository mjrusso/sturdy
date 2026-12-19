# Releasing Sturdy

Run these commands in `nix develop` from the repository root.

1. Set `@version` in `mix.exs`. Move unreleased changes into a versioned
   section in [CHANGELOG.md](CHANGELOG.md). Update the dependency in the
   README's **Install** and **Quickstart** sections and point its HexDocs
   links to the new version. Point the example links in the README and
   the new changelog entry to the release tag.
2. Build and verify the release locally.

   ```sh
   just bootstrap deps
   just precommit
   mix kettlecorn.install
   just test-kettlecorn
   just docs test-package
   ```

   Open `doc/readme.html` and check that the quickstart appears without the
   README banner. Check that the API source links use the release tag.
   The package test runs the store contract and the README quickstart
   without Kettlecorn. It replaces the quickstart's `Mix.install` line
   so the script uses the unpacked archive before the release is on Hex.
3. Commit the release changes locally. Tag the commit and push only the
   tag. These commands use version 0.1.0.

   ```sh
   git tag -a v0.1.0 -m "Sturdy 0.1.0"
   git push origin v0.1.0
   ```
4. Wait for the tag's checks to pass. Sign in with `mix hex.user auth` if
   needed. Use `mix hex.publish --dry-run` to build and check the package
   locally, then publish the package and its docs with `mix hex.publish`.
   See the [Hex publishing guide](https://hex.pm/docs/publish).
5. Run the published README quickstart unchanged. Verify the dependency
   from a separate Mix project. Check the [Hex package](https://hex.pm/packages/sturdy)
   and the API reference and source links on [HexDocs](https://hexdocs.pm/sturdy/).
6. Push `main` once the package and docs are available. This keeps the
   website from linking to an unpublished release.

## Deploy the project website

The [site workflow][site-workflow] publishes `site/` to
[GitHub Pages](https://mjrusso.github.io/sturdy/) when the site or its
workflow changes on `main`. After deployment, check that the page and
logo load and the package and documentation links work.

[site-workflow]: https://github.com/mjrusso/sturdy/blob/main/.github/workflows/site.yml
