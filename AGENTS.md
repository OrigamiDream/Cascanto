# Working on Cascanto

## Making changes

- For every task that changes the repository, create a fresh Git worktree, attach it to the current chat, and do the work there. Read-only tasks can use the existing checkout.
- Look for an existing implementation before adding code. Reuse or extend it and move all relevant callers onto the same shared implementation. Do not duplicate the logic in a separate implementation.
- Leave `README.md` untouched. Keep it clean and simple.
- Never include the user's real name or literal home-directory account name anywhere in the project. Use relative paths, `$HOME`, or platform APIs for home directories.
- When the changes are ready, always open a pull request. Explain the purpose of the changes and give reviewers steps to verify them, including the expected results.

## Reviewing and merging open pull requests

When asked to review and merge open PRs, review each one against its stated purpose. If their goals conflict, adjust the implementation to reconcile the intended behaviors and verify them together. Use only **Squash and merge** to merge each requested PR into `main`.

After merging, run `./build-app.sh` on this Mac from the updated `main`. Give the author the path to the resulting `dist/Cascanto.app` so they can test it.

## Publishing a release

Before triggering the GitHub Actions DMG release workflow, run all necessary tests locally on the release commit, including `swift test -c release --no-parallel`. Proceed only after they pass.

If new commits land on `main` during publication, check their impact. Do not interrupt the running release unless those changes affect Cascanto's behavior.
