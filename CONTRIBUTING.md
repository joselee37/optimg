# Contribute

A mistake in optimg can destroy photos for good. When something isn't certain, it keeps the original, and so should your change.

- Found a security problem? Follow [SECURITY.md](SECURITY.md).
- Before a larger change, open an [issue](https://github.com/joselee37/optimg/issues), so that we can agree on it first.
- Read [docs/design.md](docs/design.md) and the rules in [CLAUDE.md](CLAUDE.md). They apply to people too.
- [Develop](README.md#develop) in the README says how to set up the tools.
- Add a test for what you change. Tests use only photos they made themselves, never yours.
- Run `mise run lint` and `mise run test`. GitHub runs them for your pull request too, and both must pass.
- If you change the Swift or Kotlin code, also run `mise run test-ios` or `mise run test-android`, and say so in the pull
  request. GitHub doesn't run these. **`test-ios` replaces every photo in the simulator you give it.**
  Give `test-android` the serial of an emulator that you keep for tests.
- To keep your Apple team out of your commits, don't choose it in Xcode. Write `DEVELOPMENT_TEAM = <your team ID>` in
  `apps/mobile/ios/Flutter/Signing.xcconfig`, which git ignores. Don't commit your own bundle identifier either.

Your contribution is published under the [MIT license](LICENSE).
