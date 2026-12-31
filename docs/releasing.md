# Releasing

A release is one signed app with the command and the service in it. [Decision 0010](decisions/0010-bullpen-updates-itself.md) explains why, and how an installed copy knows a genuine one.

## Once on a Mac

- A **Developer ID Application** certificate in the keychain: Xcode > Settings > Accounts > Manage Certificates. Only the holder of the developer account can create one.
- A profile for Apple's check, with an app-specific password from [account.apple.com](https://account.apple.com). The keychain keeps it:

  ```bash
  xcrun notarytool store-credentials bullpen
  ```

## Each time

1. In a pull request, set the version in `ProtocolVersion.swift`, `project.pbxproj` and `plugin.json`. A test compares them. Move the entries under "Unreleased" in the changelog under the new version.
2. After it is merged, build from `main`. This signs the app, sends it to Apple, waits for the answer and staples it to the app. The zip file is only there if all of that worked:

   ```bash
   scripts/release.sh .build/releases "Developer ID Application" bullpen
   ```

3. Publish `Bullpen-<version>.zip` as a **pre-release** with the tag `v<version>` on the commit that the script names. Installed copies don't see it yet. The first five points of its text are what the app shows as changes, so start with the ones that matter most.
4. Download it with a browser on a Mac without Bullpen, install it, render something, and uninstall it. Update an installed older version to it with `bullpen update --perform <version>`, which is what the service runs, and which also finds a pre-release.
5. Remove the pre-release mark. From then on, installed copies offer it. Update one of them through the app as well.
6. Close the milestone of this version, and move the issues that are left to the next one.

A release that was published stays as it is. A mistake is fixed with the next version, because an installed copy only goes forward.
