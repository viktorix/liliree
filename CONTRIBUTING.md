# Contributing to Liliree

Thanks for helping. Liliree is in early development, so expect things to change quickly.

Read `SPEC.md` first. It covers what we're building, the design rules, and what's out of scope.

## Before you start

1. **Check the issues.** See whether an issue already covers your bug or idea.
2. **Open an issue first.** If none exists, open one and describe what you want to change. Wait for agreement on the approach before writing code. This saves you from building something that won't be merged.

## License

Liliree is licensed under the GNU Affero General Public License, version 3 or later ([LICENSE](LICENSE)), with an App Store exception ([COPYING.iOS](COPYING.iOS)).

By contributing, you agree that your contribution is licensed under the same terms: AGPLv3 or later, including the App Store exception.

There's no CLA. You keep the copyright to your contributions.

## Sign off your commits (DCO)

Every commit needs a Developer Certificate of Origin sign-off. It confirms you wrote the code or have the right to submit it under the project license. See [developercertificate.org](https://developercertificate.org).

Add it with `-s`:

```bash
git commit -s -m "Fix cover cache eviction"
```

This adds a line like:

```
Signed-off-by: Your Name <you@example.com>
```

Pull requests with unsigned commits can't be merged.

## Pull requests

- One topic per pull request. Keep them small.
- Branch from `main` and open the pull request against `main`.
- Link the issue your pull request addresses.
- CI must pass: the app builds and all package tests pass.
- Test your change on a device or simulator, and say how you tested it.
- Changes to the `Core` package (models and protocols) go in their own pull request, before work that depends on them.
- Follow the design rules in `SPEC.md`: standard SwiftUI components, system fonts and colors, SF Symbols, Dynamic Type, VoiceOver labels.
- No analytics, tracking, or third-party SDKs that phone home.
- Liliree must work with a standard Nextcloud server. Don't add features that require installing a Nextcloud server app.

## AI-assisted contributions

Liliree is built with help from AI coding tools. AI-assisted contributions are welcome, with these rules:

- Say in your pull request if you used AI tools, and which ones.
- Review and understand every line you submit. You're responsible for it, not the tool.
- Test your changes before opening a pull request.
- Your DCO sign-off still applies: you confirm you have the right to submit the code.

Pull requests that look unreviewed or untested will be closed.

## Bugs and ideas

Open an issue. For bugs, include your iOS version, device, and steps to reproduce. For sync bugs, include your server type (Nextcloud version if you know it).

## Security issues

Don't report security vulnerabilities in public issues. See [SECURITY.md](SECURITY.md).
