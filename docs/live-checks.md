# Live Nextcloud checks

In Nextcloud, open **Personal settings → Security** and find the connected devices
list. Create a device-specific app password for Liliree's checks and copy it when
it appears. [Nextcloud user manual](https://docs.nextcloud.com/server/stable/user_manual/en/session_management.html)

Create a dedicated empty test parent in Files, outside the folders you use for
sync or for books. Use its absolute WebDAV path, such as `/Liliree Live Tests`.
The suite creates a uniquely named child and removes that child after the checks,
including when a check fails. Use the canonical HTTPS URL of the Nextcloud
installation and the account's WebDAV user ID. To test signing in by email, set
`LILIREE_LIVE_LOGIN` to the email address and keep `LILIREE_LIVE_USER` set to the
WebDAV user ID. Leave the login prompt blank to use the user ID for both.

In a local zsh terminal at the repository root, enter the settings at the prompts.
The password prompt hides input and keeps the value out of shell history.

```zsh
(
  read -r 'LILIREE_LIVE_URL?Nextcloud HTTPS URL: '
  read -r 'LILIREE_LIVE_USER?WebDAV user ID: '
  read -r 'LILIREE_LIVE_LOGIN?Login name (email, or blank to use the WebDAV user ID): '
  read -rs 'LILIREE_LIVE_APP_PASSWORD?App password: '
  printf '\n'
  read -r 'LILIREE_LIVE_FOLDER?Dedicated test parent path: '
  export LILIREE_LIVE_URL LILIREE_LIVE_USER LILIREE_LIVE_APP_PASSWORD LILIREE_LIVE_FOLDER
  if [[ -n $LILIREE_LIVE_LOGIN ]]; then
    export LILIREE_LIVE_LOGIN
  else
    unset LILIREE_LIVE_LOGIN
  fi
  swift test --package-path Packages/CloudClient --filter LiveNextcloudChecks
)
```

The local macOS suite skips if a required variable is missing or CI is detected. Simulator
runs always skip. The table shows the generated child name and pass/fail results.
If the server cannot confirm cleanup, check the test parent for that child.

After the file checks and scratch cleanup, the suite uses the supplied app
password to verify that the production profile request restores the test account.
The test uses an in-memory credential store and reports through XCTest.

To opt in to the final revocation check, put `LILIREE_LIVE_REVOKE=1` before the
`swift test` command in the example. **This revokes the exact app password you
supply.** Use a disposable app password you created for this run. After the
other checks pass, the suite calls sign-out and verifies that Nextcloud rejects
that password. CI skips this check along with the rest of the live suite.

| Check | What it verifies |
| --- | --- |
| Root listing includes the test folder (or its top-level ancestor) and uses root-relative paths | The folder picker can browse the Files root without exposing the WebDAV user ID as a folder. |
| First PUT returns an ETag | The next update has a version to compare against. |
| Stale `If-Match` fails with `preconditionFailed` | An intervening write survives. |
| Existing-file `If-None-Match: *` fails with `preconditionFailed` | Creating a file cannot replace a competing creation. |
| Current `If-Match` succeeds with a new ETag | An update can proceed when its version is current. |
| The ETag from `readVersionedFile` succeeds in a conditional PUT | The version read by sync can protect the next update. |
| The ETag from `readVersionedFile` is strong and has no compression suffix, or is nil | A weak or compression-specific version cannot be used for `If-Match`. |
| Conditional update with a missing parent yields `preconditionFailed` | The engine can re-read and decide after the folder disappears. |
| Missing file read yields `notFound` | The engine can distinguish absence from an unavailable server. |
| Download returns the uploaded bytes | The file service delivers the original contents. |
| Missing download yields `notFound` and preserves the local file | A failed download leaves an existing local copy intact. |
