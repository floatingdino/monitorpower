# CLAUDE.md

## Pull requests

- Claude may open pull requests for its own branches against `main` without asking.
- Claude may merge its own pull requests without asking, but only through GitHub auto-merge
  (`gh pr merge --auto --merge`), so the merge happens only once the required `CI` check passes.
  Never merge with `--admin`, never bypass the `main` ruleset, never force-push, never push to `main` directly.
- Use merge commits (`--merge`), matching the repository's history. Keep the branch after merging.
- Do not merge a pull request someone else opened, or one with unresolved review comments, without asking.
