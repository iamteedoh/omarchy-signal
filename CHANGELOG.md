# Changelog

## [0.7.1](https://github.com/iamteedoh/omarchy-signal/compare/v0.7.0...v0.7.1) (2026-12-06)


### Bug Fixes

* isolate link preview workers and clean up outgoing preview images ([#55](https://github.com/iamteedoh/omarchy-signal/issues/55)) ([f003ca2](https://github.com/iamteedoh/omarchy-signal/commit/f003ca20f5eeacc54e60fe5856b2eef5bb9e5e1b))

## [0.7.0](https://github.com/iamteedoh/omarchy-signal/compare/v0.6.1...v0.7.0) (2026-12-01)


### Features

* add link previews, off by default ([#53](https://github.com/iamteedoh/omarchy-signal/issues/53)) ([dc1dc3a](https://github.com/iamteedoh/omarchy-signal/commit/dc1dc3ace108e6710ff0ed326d3a956392fbbd0d))
* make links in messages clickable in the chat window and popup ([#40](https://github.com/iamteedoh/omarchy-signal/issues/40)) ([e46cf3f](https://github.com/iamteedoh/omarchy-signal/commit/e46cf3f171b768427a49f8c165f6ce1de9f0d5de))

## [0.6.1](https://github.com/iamteedoh/omarchy-signal/compare/v0.6.0...v0.6.1) (2026-11-15)


### Bug Fixes

* stop the Hyprland window handlers erroring on windows with no address ([#38](https://github.com/iamteedoh/omarchy-signal/issues/38)) ([9146499](https://github.com/iamteedoh/omarchy-signal/commit/9146499549f86cea0051f890c601087846882e33))

## [0.6.0](https://github.com/iamteedoh/omarchy-signal/compare/v0.5.1...v0.6.0) (2026-11-15)


### Features

* add voice calls with live telemetry and waveforms ([#34](https://github.com/iamteedoh/omarchy-signal/issues/34)) ([9aca735](https://github.com/iamteedoh/omarchy-signal/commit/9aca7351e6eaf296e614ae2719178687a6756935))
* draw chat window messages like the terminal client ([#31](https://github.com/iamteedoh/omarchy-signal/issues/31)) ([53273b7](https://github.com/iamteedoh/omarchy-signal/commit/53273b741401db6ad13f43251d6273c75f4248ab))
* redraw the client as an instrument panel with telemetry ([#33](https://github.com/iamteedoh/omarchy-signal/issues/33)) ([bea7048](https://github.com/iamteedoh/omarchy-signal/commit/bea70485d530e25e958b93477b37b3926774b515))


### Documentation

* lead the README with a demo video and refresh its pictures ([#35](https://github.com/iamteedoh/omarchy-signal/issues/35)) ([aff4664](https://github.com/iamteedoh/omarchy-signal/commit/aff4664812deb8605c05dca9898c7f92626388c4))
* move the Quake console note out of the top of the README ([#36](https://github.com/iamteedoh/omarchy-signal/issues/36)) ([52a992f](https://github.com/iamteedoh/omarchy-signal/commit/52a992f147be3192dd5356803c314fbae86a2c81))

## [0.5.1](https://github.com/iamteedoh/omarchy-signal/compare/v0.5.0...v0.5.1) (2026-11-13)


### Bug Fixes

* enforce disappearing messages and harden the socket, clipboard and updater ([#29](https://github.com/iamteedoh/omarchy-signal/issues/29)) ([7627d64](https://github.com/iamteedoh/omarchy-signal/commit/7627d64eb240e06a7fa31da1c00bf249a662e345))

## [0.5.0](https://github.com/iamteedoh/omarchy-signal/compare/v0.4.4...v0.5.0) (2026-11-13)


### Features

* native Omarchy look, socket client and in-place updates ([#27](https://github.com/iamteedoh/omarchy-signal/issues/27)) ([496f823](https://github.com/iamteedoh/omarchy-signal/commit/496f823f560fb604e1944e4c07d8b77bc7fe1d4b))


### Documentation

* refresh the terminal client screenshots and README ([#28](https://github.com/iamteedoh/omarchy-signal/issues/28)) ([3547f95](https://github.com/iamteedoh/omarchy-signal/commit/3547f9503484697e6a6fb9765f67f23055612577))


### Continuous Integration

* add an owner-only workflow that files an issue in the private tracker ([#25](https://github.com/iamteedoh/omarchy-signal/issues/25)) ([0ee9cea](https://github.com/iamteedoh/omarchy-signal/commit/0ee9cea521099e1855099f2d2985e93ff97350d6))

## [0.4.4](https://github.com/iamteedoh/omarchy-signal/compare/v0.4.3...v0.4.4) (2026-09-28)


### Bug Fixes

* leave a disabled bridge service off after Omarchy updates ([#24](https://github.com/iamteedoh/omarchy-signal/issues/24)) ([79bb3d5](https://github.com/iamteedoh/omarchy-signal/commit/79bb3d599559334abcd36ba5f4fe995b5c0ec408))


### Continuous Integration

* pin every GitHub Action to a verified commit SHA ([#22](https://github.com/iamteedoh/omarchy-signal/issues/22)) ([b881bb9](https://github.com/iamteedoh/omarchy-signal/commit/b881bb93a2a0b9ef229785097e962adecd31488c))

## [0.4.3](https://github.com/iamteedoh/omarchy-signal/compare/v0.4.2...v0.4.3) (2026-09-18)


### Documentation

* say what the logging guarantee actually covers ([#21](https://github.com/iamteedoh/omarchy-signal/issues/21)) ([e63d664](https://github.com/iamteedoh/omarchy-signal/commit/e63d664d66e485a47a4e3350052b4008fbf4b452))
* warn that the release override marker must appear once in a PR body ([#19](https://github.com/iamteedoh/omarchy-signal/issues/19)) ([2807d92](https://github.com/iamteedoh/omarchy-signal/commit/2807d9224c8ec0456e844648f264fd84dc02a808))

## [0.4.2](https://github.com/iamteedoh/omarchy-signal/compare/v0.4.1...v0.4.2) (2026-09-18)


### Bug Fixes

* keep the installer from corrupting the Omarchy menu file ([5e79615](https://github.com/iamteedoh/omarchy-signal/commit/5e79615e4afcf34405805d68a1792bda18d51de5))
* keep the installer from truncating bindings.lua when a marker is missing ([5e79615](https://github.com/iamteedoh/omarchy-signal/commit/5e79615e4afcf34405805d68a1792bda18d51de5))
* report the installed release from --version and status ([#16](https://github.com/iamteedoh/omarchy-signal/issues/16)) ([3551063](https://github.com/iamteedoh/omarchy-signal/commit/3551063c53678de2ec59c0237921c7b1bc65b77c))
* stop the install-time QML check failing at random ([5e79615](https://github.com/iamteedoh/omarchy-signal/commit/5e79615e4afcf34405805d68a1792bda18d51de5))
* wrap the chat window's bottom legend instead of cutting it off ([5e79615](https://github.com/iamteedoh/omarchy-signal/commit/5e79615e4afcf34405805d68a1792bda18d51de5))


### Tests

* run the installer end to end, and verify its copy list by running it ([5e79615](https://github.com/iamteedoh/omarchy-signal/commit/5e79615e4afcf34405805d68a1792bda18d51de5))


### Build & Packaging

* put every kind of change in the release notes ([5e79615](https://github.com/iamteedoh/omarchy-signal/commit/5e79615e4afcf34405805d68a1792bda18d51de5))

## [0.4.1](https://github.com/iamteedoh/omarchy-signal/compare/v0.4.0...v0.4.1) (2026-09-17)


### Bug Fixes

* work on Omarchy 4.0.0, and catch version-skewed APIs in CI ([#14](https://github.com/iamteedoh/omarchy-signal/issues/14)) ([b427b66](https://github.com/iamteedoh/omarchy-signal/commit/b427b6676ea6dd73b8179f1440d165da10e77085))

## [0.4.0](https://github.com/iamteedoh/omarchy-signal/compare/v0.3.0...v0.4.0) (2026-09-16)


### Features

* installer shows progress for every step ([#11](https://github.com/iamteedoh/omarchy-signal/issues/11)) ([66270f1](https://github.com/iamteedoh/omarchy-signal/commit/66270f14b9c2cb2d8c70564121412e8c84459d3b))
* multi-line message box in the popup and chat window ([#12](https://github.com/iamteedoh/omarchy-signal/issues/12)) ([650f7ab](https://github.com/iamteedoh/omarchy-signal/commit/650f7ab3e87f2911535f93e25fe2497ca7706334))

## [0.3.0](https://github.com/iamteedoh/omarchy-signal/compare/v0.2.0...v0.3.0) (2026-09-16)


### Features

* copy and paste with mouse and keyboard ([#8](https://github.com/iamteedoh/omarchy-signal/issues/8)) ([7f200b0](https://github.com/iamteedoh/omarchy-signal/commit/7f200b0bbb74010f48d17ed10c242ba4ff84c057))
* SUPER+W closes the popup conversation and the QR code ([#9](https://github.com/iamteedoh/omarchy-signal/issues/9)) ([660be16](https://github.com/iamteedoh/omarchy-signal/commit/660be162f34a72cd2209ac6e34e0c74d1fcb1b29))

## [0.2.0](https://github.com/iamteedoh/omarchy-signal/compare/v0.1.0...v0.2.0) (2026-09-09)


### Features

* guide setup after omarchy plugin add, full-length README animation ([8213fdf](https://github.com/iamteedoh/omarchy-signal/commit/8213fdf48ea6220cb6001b077c2508093f5e2253))

## 0.1.0 (2026-09-08)

Initial public release. Adopts the Teedoh Labs OSS repo standard: CI
(tests + gitleaks secret scan + community & licensing checks), release
automation, GPLv3 licensing, and community health files.

All notable changes to omarchy-signal are documented here.

This project uses [Semantic Versioning](https://semver.org/spec/v2.0.0.html).
Release entries are maintained by release-please from Conventional Commit PR
titles merged into `main`.

Releases are tagged `vX.Y.Z`; the release PR also bumps `version` in
`manifest.json`, which is what the plugin marketplace displays.
