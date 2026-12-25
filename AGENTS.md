# Project Rules (ChannelHelper)

## Release & Local App Update (Overrides Global Build Rule for This Project Only)
- After every code/feature update in this project, automatically:
  1. Bump the version in `ChannelHelper.xcodeproj/project.pbxproj`:
     - Increment only the patch (last) number of `MARKETING_VERSION` (e.g., `0.2.4` -> `0.2.5`), unless the user explicitly requests a minor/major bump.
     - Increment `CURRENT_PROJECT_VERSION` by 1.
  2. Run `xcodebuild test -project ChannelHelper.xcodeproj -scheme ChannelHelper` to verify tests pass.
  3. Run `./scripts/install-app.sh` to rebuild, replace `/Applications/ChannelHelper.app`, and relaunch the local app.
