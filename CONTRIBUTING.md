# Contributing to Liliree

Thanks for helping. Read `SPEC.md` first. It covers what we're building, the design rules, and what's out of scope.

## License

Liliree is licensed under the GNU General Public License, version 3 or later ([LICENSE](LICENSE)), with an App Store exception ([COPYING.iOS](COPYING.iOS)).

By contributing, you agree that your contribution is licensed under the same terms: GPLv3 or later, including the App Store exception.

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
- CI must pass: the app builds and all package tests pass.
- Changes to the `Core` package (models and protocols) go in their own pull request, before work that depends on them.
- Follow the design rules in `SPEC.md`: standard SwiftUI components, system fonts and colors, SF Symbols, Dynamic Type, VoiceOver labels.
- No analytics, tracking, or third-party SDKs that phone home.

## Bugs and ideas

Open an issue. For bugs, include your iOS version, device, and steps to reproduce. For sync bugs, include your server type (Nextcloud version if you know it).
