# Contributing to supabase_in_app_messaging

Thanks for stopping by. supabase_in_app_messaging has one maintainer, so every
bug report, question and pull request helps, and none of them has to be
perfect: a two-line issue is enough to start.

- **Something broke, you want a feature, or you have a question?**
  [Open an issue](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/issues/new/choose).
  Only "what happened" is required, and a blank issue is fine for a question.
- **Want to write code or docs?** Pick an issue labelled
  [`good first issue`](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/labels/good%20first%20issue)
  or [`help wanted`](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/labels/help%20wanted),
  and leave a comment saying you are on it so nobody duplicates the work. An
  idea of your own is welcome too; for a large change, open an issue first so
  we can agree on the shape before you spend the time.

Please be kind ([Code of Conduct](CODE_OF_CONDUCT.md)), and report security
problems [privately](SECURITY.md), not in an issue.

## Your first contribution in 5 minutes

You need Git and **Flutter 3.32 or newer**: the oldest version `pubspec.yaml`
supports, and CI checks it. Any current stable works. The SQL tests also need
**Docker**.

```sh
# Fork the repository on GitHub, then:
git clone https://github.com/<your-user>/supabase_in_app_messaging.git
cd supabase_in_app_messaging
flutter pub get

# The Dart suite: widget tests, no Supabase project, device or emulator
flutter test -j 4

# The SQL suite: a throwaway Postgres 17 container, always removed afterwards
tool/test_sql.sh

git checkout -b fix/short-description
```

Make the change, add a test next to similar ones (see [Tests](#tests)), push
the branch and open a pull request. That's it: CI runs every other check.

### Before you push

These catch nearly everything CI does (the full list is in
[What CI checks](#what-ci-checks)):

```sh
dart format .                  # auto-format
flutter analyze --fatal-infos  # static analysis; infos fail the build
flutter test -j 4              # the Dart suite
tool/test_sql.sh               # the SQL suite, if you touched supabase/
```

`-j 4` caps the test runner at four files at a time, which keeps a laptop
responsive; leave it out on a machine with memory to spare.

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
  supabase_in_app_messaging.dart    # The public library: exports lib/src, except seen.dart
  testing.dart                      # FakeInAppMessaging, for apps' widget tests
  src/
    in_app_message.dart             # InAppMessage.tryParse: one campaign from the RPC
    in_app_messaging.dart           # InAppMessaging: fetch, cache, trigger, events, live updates
    seen.dart                       # The caps and which campaign a trigger shows (not exported)
    show_in_app_message.dart        # showInAppMessage: the banner, modal and card
test/
  in_app_message_test.dart          # Parsing
  in_app_messaging_test.dart        # The client, against a fake Supabase
  show_in_app_message_test.dart     # The widgets: layouts, buttons, dismissal, a11y
  testing_test.dart                 # FakeInAppMessaging
supabase/
  in_app_messaging.sql              # What apps run on their database: the
                                    # tables, functions, stats view and the
                                    # Realtime signal
  test/
    in_app_messaging_test.sql       # The SQL suite
tool/
  test_sql.sh                       # Runs the SQL suite on Postgres 17 in Docker
```

### Tests

A bug fix gets a test that fails without the fix.

- **Dart**: plain `flutter_test`. Parsing tests feed `InAppMessage.tryParse`
  JSON shaped like what `iam_campaigns_for()` returns; widget tests pump an app,
  call `showInAppMessage` and check what is on screen, semantics included. Add
  yours next to the ones for the same layout or method.
- **SQL**: `supabase/test/in_app_messaging_test.sql` stubs the Supabase roles,
  `auth.uid()` and their default grants, installs `supabase/in_app_messaging.sql`
  twice, then runs sections of `assert`s, each opened by an `\echo '== ...'`
  line. Add yours to the matching section. Use `test.act_as` to run as `anon`
  or `authenticated`, `test.titles` for what `iam_campaigns_for()` returns, and
  `test.expect_error` for a statement that must fail.

### Guidelines

- **The audience rules never reach the device.** `iam_campaigns` has RLS on,
  no policies and no privileges for `anon` and `authenticated`, and clients can
  only call `iam_campaigns_for()`, which returns only what the app needs to
  show a message, and, when signed in, `iam_track()`, which records their own
  events. A new table or function keeps it that way, and the SQL suite checks
  it.
- **A campaign this version cannot show is skipped**, never an error:
  `InAppMessage.tryParse` returns null for it.
- **`iam_campaigns_for()` is a contract with app versions already installed**:
  what it accepts and the JSON it returns. A change that breaks it, or the
  Dart API, is a breaking change; say so in the PR.
- `supabase/in_app_messaging.sql` must stay **re-runnable** (`if not exists`,
  `create or replace`): running it again changes nothing that is already
  right, and the SQL suite installs it twice to prove it.
- Messages stay **accessible**: screen readers announce them, larger text
  scrolls instead of overflowing, and back dismisses every layout. The widget
  tests check each of these.
- The package depends on Flutter, `supabase` and `shared_preferences` alone;
  a new runtime dependency needs a good reason.
- All **public** members need `///` documentation comments, in **English**
  (pub.dev scores dartdoc coverage).
- Match the existing style; `analysis_options.yaml` is the source of truth.

### Commit messages

This project uses **Conventional Commits**, lowercase after the prefix
(`feat: show campaigns as a banner, modal or card`, as in `git log`): they keep
the history readable and make the next version bump obvious at a glance. Don't
let it block you; a title can be fixed before merge.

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
| `min Flutter (3.32.0)` | analyze and the Dart suite on the oldest Flutter `pubspec.yaml` claims |
| `pana` | pub.dev's scorer; fails on any pub point below the maximum |
| `dependency review` | fails if the PR adds a package or action with a known vulnerability |
| `sql` | `tool/test_sql.sh`: the SQL suite on Postgres 17 |

Actions in `.github/workflows/` are pinned to a full commit SHA with the version
as a trailing comment (`uses: owner/action@<sha> # vX.Y.Z`); Dependabot keeps
both up to date. A tag can be moved to point at other code; a SHA cannot.

## For maintainers

### Releasing

1. In one commit, set `version:` in `pubspec.yaml` and make the top heading of
   `CHANGELOG.md` `## X.Y.Z`, crediting outside contributors.
2. Merge it, then push the tag:

   ```sh
   git tag vX.Y.Z
   git push origin vX.Y.Z
   ```

   The `Release` workflow (`.github/workflows/release.yaml`) refuses a tag
   that does not match `pubspec.yaml` or whose version is not the top heading
   of `CHANGELOG.md`, re-runs analyze, the Dart suite and the SQL suite,
   publishes to pub.dev (automated publishing through the `pub.dev`
   environment, no secret involved), and then creates the GitHub Release from
   the changelog section plus GitHub's generated notes, grouped by PR label
   (`.github/release.yml`). A version with a `-` (`0.2.0-dev`) is marked as a
   prerelease. Label PRs as they merge and the notes sort themselves.
3. Do not run `flutter pub publish` by hand: the tag does it, and a version
   already on pub.dev makes the workflow fail. The one exception is the very
   first version, because pub.dev only enables automated publishing for a
   package that already exists. That publish, and the pub.dev and GitHub
   settings automated publishing needs, are listed in
   [#23](https://github.com/Franklyn-R-Silva/supabase_in_app_messaging/issues/23).

### Dependency updates

Dependabot opens PRs monthly for the GitHub Actions and for the pub
dependencies (package and example), each ecosystem grouped. Updates wait seven
days after a release, so a hijacked one is usually pulled before it reaches a
PR; security fixes come right away. They go through the same checks as
anything else.

## How I use AI

- I use Claude Code to draft code, tests and docs.
- I read and review every diff myself and run the tests before merging. Each PR
  says where I checked it by hand, or that I didn't.
- Commits made with AI help keep their `Co-Authored-By: Claude` trailer, so it
  stays visible in the history.

## License

By contributing, you agree that your contributions will be licensed under the
project's [MIT License](LICENSE).
