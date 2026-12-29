# Contributing to supabase_remote_config

Thanks for stopping by. supabase_remote_config has one maintainer, so every
bug report, question and pull request helps, and none of them has to be
perfect: a two-line issue is enough to start.

- **Something broke, or you want a feature?**
  [Open an issue](https://github.com/Franklyn-R-Silva/supabase_remote_config/issues/new/choose).
  Only "what happened" and one checkbox are required.
- **A question, or not sure it is a bug?** Ask in
  [Discussions](https://github.com/Franklyn-R-Silva/supabase_remote_config/discussions/categories/q-a).
- **Want to write code or docs?** Pick an issue labelled
  [`good first issue`](https://github.com/Franklyn-R-Silva/supabase_remote_config/labels/good%20first%20issue)
  or [`help wanted`](https://github.com/Franklyn-R-Silva/supabase_remote_config/labels/help%20wanted),
  and leave a comment saying you are on it so nobody duplicates the work. An
  idea of your own is welcome too.
- **A small fix you'll make yourself?** No issue needed: open the pull request
  directly and describe the problem in it.
- **A new feature or a change to the public API?** Open an issue first, so we
  can agree on the approach before you spend the time.

Please be kind ([Code of Conduct](CODE_OF_CONDUCT.md)), and report security
problems [privately](SECURITY.md), not in an issue.

## Your first contribution in 5 minutes

You need Git and **Flutter 3.35 or newer**: the oldest version `pubspec.yaml`
supports, and CI checks it. Any current stable works. The SQL tests also need
**Docker**.

```sh
# Fork the repository on GitHub, then:
git clone https://github.com/<your-user>/supabase_remote_config.git
cd supabase_remote_config
flutter pub get

# The Dart suite: a mocked Supabase client, no project, device or emulator
flutter test

# The SQL suite: a throwaway Postgres 17 container, always removed afterwards
tool/test_sql.sh

git checkout -b fix/short-description
```

To try the client against a real Supabase project, see
[example/README.md](example/README.md).

Make the change, add a test next to similar ones (see [Tests](#tests)), push
the branch and open a pull request. That's it: CI runs every other check.

### Before you push

These catch nearly everything CI does (the full list is in
[What CI checks](#what-ci-checks)):

```sh
dart format .                  # auto-format
flutter analyze --fatal-infos  # static analysis; infos fail the build
flutter test                   # the Dart suite
tool/test_sql.sh               # the SQL suite, if you touched supabase/
```

### After you open the pull request

- **First PR here?** GitHub holds the CI run until the maintainer approves it.
  That is GitHub's default for forks, not a judgement on your change.
- **CI goes red and you don't know why?** Say so in the PR. Help is part of the
  review.
- **No version bump, no changelog entry needed.** Both are written when a
  release is cut, and you are credited there.
- With *Allow edits by maintainers* checked, small fixups (a doc line, a test
  name) can be pushed onto your branch instead of going back and forth.
- Draft PRs are welcome when you want feedback early.

## Changing the code

### Where things live

```
lib/
  supabase_remote_config.dart       # The client: RemoteConfig and ValueSource
test/
  supabase_remote_config_test.dart  # The Dart suite
supabase/
  remote_config.sql                 # What apps run on their database: tables,
                                    # rule evaluation and remote_config_fetch()
  test/
    remote_config_test.sql          # The SQL suite
tool/
  test_sql.sh                       # Runs the SQL suite on Postgres 17 in Docker
example/
  lib/main.dart                     # A one-screen app: fetch, activate, show a value
```

### Tests

A bug fix gets a test that fails without the fix.

- **Dart**: `test/supabase_remote_config_test.dart` builds a real
  `SupabaseClient` on an `http` `MockClient`, so no test reaches Supabase, and
  stubs the disk cache with `SharedPreferences.setMockInitialValues`. Add yours
  next to the ones for the same method.
- **SQL**: `supabase/test/remote_config_test.sql` stubs the Supabase roles and
  their default grants, installs `supabase/remote_config.sql` twice, then runs
  sections of `assert`s, each opened by an `\echo '== ...'` line. Add yours to
  the matching section. Use `test.act_as` to run as `anon` or `authenticated`,
  and `test.expect_error` for a statement that must fail.

### Guidelines

- **Rules never reach the device.** The tables have RLS on, no policies and no
  privileges for `anon` and `authenticated`, and clients can only call
  `remote_config_fetch()`. A new table or function keeps it that way, and the
  SQL suite checks it.
- **A rule this version does not understand is false**, never an error and
  never a match.
- **`remote_config_fetch()` is a contract with app versions already
  installed**: what it accepts and the `{key: value}` it returns. A change
  that breaks it, or the Dart API, is a breaking change; say so in the PR.
- `supabase/remote_config.sql` must stay **re-runnable** (`if not exists`,
  `create or replace`): running it again changes nothing that is already
  right, and the SQL suite installs it twice to prove it.
- The getters **never throw**: a missing value or a wrong type returns the
  default.
- The runtime dependencies are `supabase` and `shared_preferences`; a new one
  needs a good reason.
- All **public** members need `///` documentation comments, in **English**
  (pub.dev scores dartdoc coverage).
- Match the existing style; `analysis_options.yaml` is the source of truth.

### Commit messages

This project uses **Conventional Commits**: they keep the history readable and
make the next version bump obvious at a glance. Don't let it block you; a
title can be fixed before merge.

| Prefix | When to use | Version effect |
|---|---|---|
| `feat: ...` | New feature | minor bump |
| `fix: ...` | Bug fix | patch bump |
| `feat!: ...` | Breaking change | major bump |
| `docs: ...` | Documentation only | no bump |
| `test: ...` | Adding/fixing tests | no bump |
| `refactor: ...` | Refactor without behavior change | no bump |
| `chore: ...` / `ci: ...` | Maintenance, CI, tooling | no bump |

### What CI checks

Every PR runs these, and a PR is merged only when they are green:

| Check | What it runs |
|---|---|
| `check` | format, `flutter analyze --fatal-infos`, `flutter pub publish --dry-run` |
| `test (stable)` | the Dart suite on stable Flutter |
| `test (beta)` | the same on the next Flutter |
| `min Flutter (3.35.0)` | analyze and the Dart suite on the oldest Flutter `pubspec.yaml` claims |
| `pana` | pub.dev's scorer; fails on any lost pub point, except the WASM ones `pointycastle` costs through `supabase` |
| `dependency review` | fails if the PR adds a package or action with a known vulnerability |
| `sql` | `tool/test_sql.sh`: the SQL suite on Postgres 17 |

Actions in `.github/workflows/` are pinned to a full commit SHA with the version
as a trailing comment (`uses: owner/action@<sha> # vX.Y.Z`); Dependabot keeps
both up to date. A tag can be moved to point at other code; a SHA cannot.

## For maintainers

### Release process

1. In one commit, set `version:` in `pubspec.yaml` and make the top heading of
   `CHANGELOG.md` `## X.Y.Z`, crediting outside contributors.
2. Merge it, then push the tag:

   ```sh
   git tag vX.Y.Z
   git push origin vX.Y.Z
   ```

   The `Release` workflow re-runs analyze, the Dart suite and the SQL suite,
   refuses a tag that does not match `pubspec.yaml` or has no `## X.Y.Z`
   section in `CHANGELOG.md`, publishes to pub.dev (automated publishing
   through the `pub.dev` environment, no secret involved), and then creates
   the GitHub Release from the changelog section plus GitHub's generated
   notes, grouped by PR label (`.github/release.yml`). A version with a `-`
   (`0.2.0-dev`) is marked as a prerelease. Label PRs as they merge and the
   notes sort themselves.
3. Do not run `flutter pub publish` by hand: the tag does it, and a version
   already on pub.dev makes the workflow fail. The one exception is the very
   first version, because pub.dev only enables automated publishing for a
   package that already exists.

### Dependency updates

Dependabot opens PRs monthly for the GitHub Actions and for the pub
dependencies (package and example), each ecosystem grouped. Updates wait seven
days after a release, so a hijacked one is usually pulled before it reaches a
PR; security fixes come right away. They go through the same checks as
anything else.

## License

By contributing, you agree that your contributions will be licensed under the
project's [MIT License](LICENSE).
