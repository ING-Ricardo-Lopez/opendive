# Contributing

Start from main. Keep a change focused and include a regression test. Run swift test and swift test -c release. For input changes run scripts/test-pointer.sh on an interactive Mac with Accessibility permission and keep your mouse still. Describe the macOS version, tests and any permissions affected in the pull request. Never include credentials or personal screenshots.

Maintainers can push a vX.Y.Z-beta.N tag to create a prerelease draft. Public drafts default to source only. Set BETA_UNNOTARIZED to true as a repository variable only for explicit developer previews. For signed builds, use a clean tagged checkout with DEVELOPER_ID, NOTARY_PROFILE and OPENDIVE_NOTARIZE=1 set when running scripts/release.sh with the tag. Review assets, checksums and notes before publishing.
