# Docs and agents

What each repo doc holds, how docs and copy are written, how a change goes from commit to release, and the rules every coding agent follows.

## What each doc holds

- **README.md** is the overview for a first orientation; where a product has users, it is also the manual of every feature, command and setting. [review]
- **AGENTS.md** is the repo's one deep guide, for agents and developers alike, and is read before any change. [review]
- AGENTS.md gives the conventions with their reasons, a "known traps" list naming the failure each trap prevents, and a recipe or checklist for each common change (an endpoint, a field, a setting, a feature) that new work is run against. [review]
- AGENTS.md links to `shared/standards/README.md`, for agents that don't read CLAUDE.md. [review]
- AGENTS.md names each departure from the shared standards with its reason, under "Departures from the standards", and keeps a separate "Not yet meeting the standards" list: what falls short of which rule, and since when. The project meets the standards when that list is empty and holds every gap there is ([README.md](README.md#where-a-project-may-differ), which has a line of each and the way an older single list is split). [review]
- A departure waiting on a decision the owner hasn't made isn't a reason: it is listed under "Not yet meeting the standards", naming what it waits for, until the owner decides. [review]
- **docs/ops.md** is the runbook for the live site, and holds what [deploy-and-ops.md](deploy-and-ops.md#what-docsopsmd-holds) lists. [review]
- **CLAUDE.md** is exactly the form in [README.md](README.md#how-a-repo-uses-this-guide): it imports `@AGENTS.md` and `@shared/standards/README.md`, and the repo's own rules live in AGENTS.md. `task shared:repo:check` and `docs.yml` fail on any other form, or on a missing AGENTS.md. [CI]
- **CONTRIBUTING.md** only says how to propose and submit a change: how to report a bug (steps, expected, actual, environment), and to open an issue before anything beyond a small, obvious fix. [review]
- **CHANGELOG.md** is the only changelog (one per versioned part, below). It lists what a user could notice, and any deploy that changes behavior; for shared-tooling, a user is a project that takes the release. What an entry says is under [What a changelog entry says](#what-a-changelog-entry-says). [review]
- Git history, subjects and bodies, is the record of every change, so there is no second changelog file. [review]
- CHANGELOG.md follows Keep a Changelog: an `## [Unreleased]` section at the top collects bullets under Added, Changed, Deprecated, Removed, Fixed or Security, and a release turns it into `## [x.y.z] - YYYY-MM-DD`. [review]
- Every `## [x.y.z]` heading and `## [Unreleased]` has its compare link, as a link reference at the foot of the file: each version against the one before it, the oldest to its own tag, and Unreleased against the newest. A part whose manifest carries four numbers (a Dalamud plugin's `4.0.0.0`) heads its versions with all four. [CI]
- The links are written by tooling, not by hand: `task shared:changelog:links` writes or refreshes them from the headings, the tag names and the origin remote, so a project runs it in the change that adds a version's section (CI tags the version once it lands), and shared-tooling's `task release` writes its own. `docs.yml` fails on a heading without one. [CI]
- A repo with two parts versioned and tagged apart, such as an app and its Dalamud plugin, keeps one CHANGELOG.md per part: the app's at the root, tagged `vX.Y.Z`, and the other's in that part's folder (`plugin/CHANGELOG.md`), tagged with the folder's name before the version (`plugin-v1.4.0`). Each has its own Unreleased section and links (`task shared:changelog:links -- -Path plugin/CHANGELOG.md -TagPrefix plugin-v`), its release notes come from its own file, and the repo's `docs.yml` call lists both (`changelogs: CHANGELOG.md plugin/CHANGELOG.md`). [Two parts versioned apart](#two-parts-versioned-apart) works one through. [CI]
- A version whose release was never tagged is tagged at its release commit, or its heading is dropped: its link would go to a tag page that doesn't exist. `task shared:changelog:links` names each one, and meanwhile links the oldest tagged version to its own tag page rather than a compare with it. [review]
- An app that shows its changelog reads CHANGELOG.md at build time: there is no changelog table, hand-written page or API. [review]
- **PLAN.md** holds the product decisions, the data model and the phase order, and is read before anything structural changes. An app with product decisions keeps one; a plugin, a static site or a small tool with none to record needs none. [review]
- A feature that doesn't fit the plan changes PLAN.md first, in the same change. [review]
- A repo's own plan covers only what is specific to it, and links to shared-tooling's `standards/` rather than repeating them. [review]
- **docs/decisions.md** gets a dated one-line entry (`- YYYY-MM-DD — ...`) for each decision worth remembering; the reasoning behind a larger one goes in PLAN.md. A repo needs one only once it has such a line to write, as when a standard asks for one (an accessibility exception, say); a plugin or a static site may have neither file. [review]
- A rollout plan, the list of what a project must change to move onto shared-tooling or onto a release, ends with a status line under its heading once its last item is done, `Rollout complete, YYYY-MM-DD.`, so a finished plan never reads as open work. Its tables stay as the record; anything left open moves to AGENTS.md's "Not yet meeting the standards" first. [review]
- **API.md** holds only the conventions; the endpoint list is the OpenAPI spec generated from code, served with an interactive reference (see [api-and-realtime.md](api-and-realtime.md)). [test]
- Each OpenAPI operation's description states its guard: public, auth, admin or `permission:<key>`. [test]
- Where a project has a rules document (domain rules, a grammar), it is authoritative, and code comments and tests cite its numbered rules. [review]
- A rule changes in the rules document first, then in the code and tests, in the same commit. [review]
- `.env.example` lists every setting with an explanation. [review]
- A deploy script documents its whole run in comment-based help, read with `Get-Help .\scripts\deploy.ps1 -Full`. [review]
- An audit or work list orders its sections by risk and tags each item with impact and effort, plus a Where, a Fix and a Verify step. [review]
- An audit records each measurement with the command that produced it, and lists the claims that failed verification so nobody chases them again. [review]

## What a changelog entry says

- A CHANGELOG is a list of changes, not a document: one bullet per change a user could notice, in a sentence or two, saying what changed as the user meets it. How it was built, the design behind it and the options weighed belong in the commit and the plan. [review]
- It is project-agnostic, as a comment is ([comments.md](comments.md)): no entry names another project, a plan, a standards document, an audit, a ticket, a person, or the date something was decided. A change made to follow the shared standards says so in shorthand: `Adopted the shared comment standard.`, not `Comments follow shared-tooling's standards/comments.md, as myapp's do.` [review]
- It gives no instructions: no deploy steps, commands, checklists or how-tos. A release that needs a step at deploy says so in one line and points to the steps, which are in the project's `docs/ops.md` ([deploy-and-ops.md](deploy-and-ops.md)): `Needs a one-time step at deploy (docs/ops.md, Upgrading to 5.2.0).` [review]
- It leaves out what no user could notice: refactors, renamed internals, tests, coverage, lint and CI. A change of that kind is listed only for what a user sees or does differently (a new required setting, a renamed flag, a removed endpoint). [review]
- It names what the user knows (a page, a setting, a command, a flag, an endpoint, a message), not file paths, packages, functions or tables, unless that is what the user touches. For shared-tooling, whose users are projects, a workflow input, a task or a module function is exactly that. [review]
- A fix says what was wrong as the user saw it, not its cause in the code. [review]
- Released entries follow the same rules: one that doesn't is cut to fit, keeping its version and date. [review]

## Two parts versioned apart

An app at 2.4.0 and its plugin at 1.4.0, in one repo, each released when it changes:

```text
CHANGELOG.md          the app's: ## [Unreleased], ## [2.4.0] ... tagged v2.4.0
plugin/CHANGELOG.md   the plugin's: ## [Unreleased], ## [1.4.0] ... tagged plugin-v1.4.0
```

A change to the plugin alone is noted under `plugin/CHANGELOG.md`'s Unreleased; one that changes both is noted in both. Each file's links compare its own tags:

```markdown
[Unreleased]: https://github.com/owner/app/compare/v2.4.0...HEAD
[2.4.0]: https://github.com/owner/app/compare/v2.3.0...v2.4.0
[1.0.0]: https://github.com/owner/app/releases/tag/v1.0.0
```

```markdown
[Unreleased]: https://github.com/owner/app/compare/plugin-v1.4.0...HEAD
[1.4.0]: https://github.com/owner/app/compare/plugin-v1.3.0...plugin-v1.4.0
[1.0.0]: https://github.com/owner/app/releases/tag/plugin-v1.0.0
```

The change that adds a version's section writes its file's links:

```bash
task shared:changelog:links
task shared:changelog:links -- -Path plugin/CHANGELOG.md -TagPrefix plugin-v
```

The repo's `docs.yml` call, and the `shared:docs:check` line of its `task check`, name both files:

```yaml
  docs:
    uses: jwill89/shared-tooling/.github/workflows/docs.yml@v1.0.0
    with:
      changelogs: CHANGELOG.md plugin/CHANGELOG.md
```

```yaml
      - task: shared:docs:check
        vars: { CHANGELOGS: CHANGELOG.md plugin/CHANGELOG.md }
```

CI's release job tags `v2.5.0` when the app's version moves and `plugin-v1.5.0` when the plugin's does, each release's notes taken from its own file's section.

## Keeping docs true

- Each rule lives in one document and the others link to it, because two copies drift. [review]
- Docs change in the same change as the code. [review]
- Docs name no removed feature, missing file or wrong file name, and describe shipped features as shipped. [review]
- A deliberate trade-off, or a change to recorded behavior, is written down with its reason in the plan or the doc it concerns, so nobody "fixes" it back later. [review]
- A code rule's reasoning also sits in a docblock where the rule applies. [review]
- A measurement or version check in a doc says when it was made. [review]

## Markdown and copy

- Markdown is linted by markdownlint-cli2 with the shared `lint/markdown` config, over every `.md` file in CI (`docs.yml`) and locally with `task shared:lint:md`. [lint: markdownlint]
- A repo's `.markdownlint-cli2.jsonc` extends the shared config and adds only its own globs and ignores. [review]
- A paragraph is one line, with no hard wrap, since Markdown sets no line length. [review]
- An error message says what happened and what to do next. [review]
- User-facing copy is plain and specific, in the owners' voice, with no jargon and no marketing clichés. [review]
- Console copy is short and imperative. [review]
- A destructive action asks first and says what it will remove. [review]
- Menu labels and page titles are in title case; all other text is in sentence case. [review]

## Working in a repo

- Before a change is done, `task check` passes locally: it runs what CI runs, in CI's order. [review]
- That includes every coverage floor CI holds (Vitest's thresholds, `task shared:go:coverage` for a Go module, PHPUnit's report read by `coverage-check.php`), every generated-file check (the committed OpenAPI spec and API types match what the code generates), the specs' type-check (`task shared:web:specs`) and everything `docs.yml` checks (`task shared:docs:check`), so a floor, a stale file or a spec's type error fails locally before it fails in CI. shared-tooling's README has the `check` task to start from. [review]
- `task lint` runs every lint and static check, the shared-file checks included, and `task check` adds the audits and every test. [review]
- Every repo has a root Taskfile with `task lint`, `task test`, `task check`, `task deploy` where it deploys, and shared-tooling's `shared:*` tasks; `task` alone lists the rest. [review]
- A check every project should run goes into shared-tooling and arrives by a release. [review]
- A project-only check is wired into both `task check` and the repo's own CI job, so a green CI means the local checks passed. [review]
- CI runs on every push to `main` and every pull request, calling shared-tooling's workflows by name at the tag `shared/` holds, then the repo's own jobs. [CI]
- The front-end checks that only read the source are joined with `+` in `web.yml`'s `scripts` (`lint+typecheck+format:check`), so they run at once. A script that writes a file another reads, such as one that generates types and compares them, stands on its own before them. [review]
- CI runs what a change needs: its first job, `changes` (`changes.yml`), names the repo's areas, and each job runs when its area changed since the last commit whose CI passed. `docs` always runs, and every job runs when CI's own files, `shared/` or the Taskfile change, or when a changed file falls in no area and isn't Markdown or an editor's settings. [review]
- Every check CI runs goes through `ci/Invoke-CiCheck.ps1`, the repo's own jobs' too, and the run's last job is `report.yml`, so a failed run has one report of what failed and where (shared-tooling's README, Adding it to a project). [review]
- A job runs on the self-hosted runners only through the repo's `CI_RUNNER` variable, on the `runs-on` line shared-tooling's README gives (runner/README.md for a Windows job), which sends another repo's pull request and Dependabot's branches to GitHub's runners: both carry code nobody on the repo has read, and a Windows job runs as the machine's user. A scheduled run goes there too, since the self-hosted runners run only while started. `docs.yml` fails any other line that reads `CI_RUNNER`, and `task shared:runs-on:sync` rewrites the older ones. [CI]
- Every `actions/upload-artifact` step sets `retention-days`: 1 for a build a later job of the run takes, 7 for what explains a failure (traces, a job's report). Without it GitHub keeps the artifact 90 days, and a private repo's count against the account's storage, from the self-hosted runners too. `task shared:artifacts:check` and `docs.yml` fail on a step without it. [CI]
- An artifact only one kind of run uses is uploaded only there: installers a release job attaches go up on a push to `main`, not on every pull request. [review]
- A fresh clone runs `git submodule update --init`, or clones with `--recurse-submodules`, before anything builds. [review]
- `shared/` moves to another release only with `task shared:update -- vX.Y.Z`, which moves the submodule and every workflow ref together, re-syncs `.editorconfig` and `.gitattributes`, and reinstalls the packages. [CI]
- That update is reviewed and committed as one change, `package-lock.json` included. [review]
- `.editorconfig` and `.gitattributes` come from `shared/repo`, with the repo's own lines only below the project marker. [CI]
- Files are LF, and a CRLF complaint is never "fixed" by changing `core.autocrlf`. [CI]
- Everything a repo holds is written in American English: docs, comments, commit messages, the CHANGELOG, user-facing copy, and the code itself, its identifiers, file names, CSS classes, tokens and API fields included (`color`, `behavior`, `canceled`, `license`, `organize`, `center`, not `colour`, `behaviour`, `cancelled`, `licence`, `organise`, `centre`). A name something else defines keeps its own spelling: GitHub's `cancelled()` and `cancelled` result, PHPStan's `analyse` command, a library's option, a quoted message. [review]
- Build output, dependencies, caches, `.env`, `deploy.config.ps1`, local database copies and C#'s `bin/` and `obj/` stay out of git. [review]
- Nothing secret is committed, and host details live in the ignored `deploy.config.ps1` (see [security.md](security.md)). [review]
- Regenerated files the repo tracks (the OpenAPI spec, the front end's API types) are committed with the change that caused them. [test]
- Commits are small and focused, one logical change each; an unrelated cleanup goes in its own commit. [review]
- A commit message is a subject line, plus a body when the diff doesn't show why. [review]
- The subject is short, imperative and specific: `Add a rate limit to the sign-in form`. [review]
- A phase or milestone isn't done until a cleanup pass over what it added has run, for reuse, simplification, efficiency and altitude, removing dead and doubled code so each thing is done one way. [review]
- Whatever the cleanup keeps on purpose is recorded with its reason. [review]
- A large change gets an independent second reader before handover. [review]
- Every review or audit finding is checked against the code before anything changes, and is dated or marked unverified. [review]

## Versions and releases

- A repo carries one app version, read from one place, and everything that shows the version reads it from there. [review]
- A Dalamud plugin keeps its own version, in its csproj `<Version>` and its manifest, as Dalamud needs, and bumps it on every release so Dalamud offers the update. [module]
- The version bump and its CHANGELOG section go in the same commit. [review]

### Choosing the bump

These apply alike to an app, a service and a plugin's own version.

- Major: something outside the app that relies on it must change, such as its public API or plugin contract, a data format others read, or a removed feature. [review]
- Minor: a new feature, or any change a user notices. [review]
- Patch: a fix that changes no behavior anyone relies on. [review]
- When a change fits more than one, the highest applies. [review]
- shared-tooling uses the same test, with the projects as what relies on it: major when a project must change its own files to take the release, minor for new rules, tasks or features (a new lint rule may raise findings), and patch for fixes that change nothing a project relies on. [review]
- A coding agent proposes the bump with its reason, and the owner confirms it before it lands. [review]

### Tags and releases

- CI makes the release tag and the GitHub Release on a green push to `main` that bumps the version; an app is never tagged by hand. [review]
- The release job runs only once every gate job has passed or been skipped because its area didn't change (`if: ${{ !failure() && !cancelled() && ... }}`), skips a version already released, and publishes that version's CHANGELOG section as the release notes. [review]
- The release job gets `contents: write` at job level, while the workflow default stays `contents: read`. [review]
- Where a tag is made by hand (shared-tooling's `task release`, or a project with no CI release yet), a lightweight tag is fine. [review]
- A hand-made tag is pushed by name (`git push origin vX.Y.Z`), since `--follow-tags` skips lightweight tags. [review]

## Rules for coding agents

- An agent never runs `git commit`, `git tag` or `git push`, or creates a repository, without the owner's explicit permission for that action, each time: it prepares the change and waits. [review]
- Pruning branches, worktrees and stashes is the owner's job. [review]
- Work happens on `main`, with no branches. [review]
- CI on GitHub is the gate, and no local pre-push or other git hook runs the checks. [review]
- When CI fails, an agent reads the run's report first (`task shared:ci:report`): the failed checks, the files and lines they name and their last lines of output, with each check's whole log beside it. It reads a raw log only when the report doesn't say why. [review]
- A small change rides along to the next real version rather than getting a release of its own. [review]
- An agent never reads a project's deploy config, `.env` files, development databases or other secrets. [review]
- An agent deploys or connects to production only when the owner asks; even then it asks before connecting, even to read logs, and changes nothing there unasked. [review]
- Each pass starts from a clean tree, with the last pass committed or stashed by the owner, so each diff stays reviewable. [review]
- A large change runs one phase per session. [review]
- Each phase or work item ends in a "Done when" or Verify check, ticked only when that check passes. [review]
- Product decisions go to the owner; the agent doesn't make them. [review]
- A finding that is really a product decision is asked about, not suppressed or skipped. [review]
- Rules that conflict go to the owner as a list to decide; the agent doesn't pick. [review]
- Anything built on an unconfirmed assumption is listed in PLAN.md's open questions with how it was built, and told to the owner on delivery. [review]
- A question about where something lives in the UI is asked with the screen in view: a screenshot or a drawing. [review]
- A removal is confirmed in plain words, never inferred from an answer about something else. [review]
- A removal the owner must confirm is left for them to do in the app, never done by a migration. [review]
- A paid service is named with its price and put to the owner as a cost before it goes into a plan. [review]
- Other projects are references for tooling and host mechanics only: nothing is copied from one for being there, and departing from them is expected wherever it is cleaner. [review]
