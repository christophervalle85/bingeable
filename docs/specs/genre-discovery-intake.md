# Genre discovery intake

**Development only. Phases 1 and 1b are merged and deployed to development. Phases 2–4 are built on `feature/genre-intake`, behind `CATALOG_GENRE_INTAKE` (off).**

The development catalog grows only from TMDB's Trending This Week and Popular lists, legacy rows and Search admissions. Shows that are never trending stay out of Discover unless someone searches for them. This step lets the daily worker find a few new titles from TMDB's TV discovery, one genre per run. It runs only on days when the worker has capacity left after its due work. New titles join the existing work queue and go through the normal season verification.

Because intake grows the catalog, this change also adds a shared size limit that every admission path in development respects: ranking, Search and intake. That keeps Browse below its 1,000-show publishing limit. Production is outside this change.

## Current limits this has to fit

Facts from the code on `feature/discover-genre-catalog` at `ceb01da`, unless another source is named:

- `syncCatalogScheduled` runs once a day at 12:00 UTC with a 540-second timeout. After 480 seconds the job stops selecting titles, stops season fetches partway through a title, and skips publishing. [Function](../../functions/index.js) · [Job](../../functions/catalog-job.js)
- When `DISCOVER_VERIFICATION_CAMPAIGN` is set, the scheduled function runs that campaign instead of the regular job. Intake doesn't run on those days.
- Every TMDB request in a run counts against one budget of 100. The source doesn't retry. A failed title is retried in a later run, with backoff. A 429 response sets the remaining budget to zero for the rest of the run. [Source](../../functions/catalog-source.js)
- The run refreshes at most 30 titles. `CATALOG_SYNC_LIMIT=30` is set in both `functions/.env` files, and the code caps it at 30. Selection goes oldest `dueAt` first, with up to 10 slots for titles from the change feed. Each change-feed title costs one extra `/tv/{id}/changes` request. Each title fetches at most 20 seasons per turn. Its show document is written only after all its seasons have been fetched.
- Fixed costs come first: up to 12 change-feed pages (always 12 at the start of a normal run) and 2 ranking requests.
- A first pass for a new title costs 1 show request plus `min(seasons, 20)` season requests per turn. The November 30 export had 769 shows and 2,065 season records, about 2.7 seasons per show. That export leans toward trending titles. [Readiness spec](scheduled-catalog-readiness.md)
- Shows also enter the queue from the ranking (any unknown trending or popular ID, every run) and from Search (up to 4 per lookup, shared cap of 12 per six hours, so up to 48 a day). Neither path checks catalog size. [Search store](../../functions/search-store.js)
- Browse refuses to publish, and keeps the previous catalog, when it would exceed 1,000 shows, 64 shelves, 450 writes or 5 MiB in one transaction, or 256 KiB in one page. Nothing removes shows, so an overflow lasts until someone intervenes. [Publisher](../../functions/discover-browse.js)
- The December 4 development rollout reported 776 shows across 16 genres. That count isn't checked from the repo. Browse's write and byte headroom hasn't been measured.

## User story

As a viewer browsing a genre shelf in development Discover, I see shows beyond the current trending set. Over time, more of them get a verified readiness label.

## Proposed behavior

1. **When it runs.** At the end of the refresh loop, before the Discover and Browse publish, and only when all of these hold:
   - `index.js` passed intake settings to the job, which it does only in the development project with `CATALOG_GENRE_INTAKE` true;
   - `store.due(time, titleLimit)` returned fewer rows than `titleLimit`;
   - every selected title was attempted, and `stats.deferred` is 0;
   - at least 1 request remains, and at least 60 seconds remain before the job's 480-second deadline (`INTAKE_TIME_RESERVE_MS`), so a slow intake request can't push the publishes out;
   - the headroom checks below pass;
   - this run's ranking admission didn't already count 900 or more shows. If it did, intake reports `catalog_full` without making a request.

   Intake only uses capacity that due work left over. A 429 on the intake request can't cost that day's refreshes, because they've already run. Admitted titles get `dueAt = now` and are refreshed in the next run.
2. **What it requests.** One call per run through a new `source.discoverGenre(genreID, page)`. This is `GET /discover/tv` with `with_genres`, `sort_by=popularity.desc`, `include_adult=false`, `vote_count.gte=20`, `language` and `page`, sent through the existing `get()` and budget. It doesn't change `discoverRanking`, so the Discover ranking stays as it is.
3. **Genres.** Twelve TMDB TV genres in this fixed order: 10759 Action & Adventure, 16 Animation, 35 Comedy, 80 Crime, 99 Documentary, 18 Drama, 10751 Family, 10762 Kids, 9648 Mystery, 10765 Sci-Fi & Fantasy, 10768 War & Politics, 37 Western. News (10763), Reality (10764), Soap (10766) and Talk (10767) are excluded. Their popular titles tend to be long-running daily shows, which cost up to 21 requests a day for days before they show up anywhere, and they matter little for binge readiness.
4. **Rotation.** The control document stores `genreIntake: {next, pages: {<genreID>: 1–5}, failures}`. A pure function `nextGenreCursor(cursor, outcome)` computes the next state:
   - **Valid page, and every unknown title on it was admitted** (`admitted === unknown.length`): that genre's page becomes `page % 5 + 1`, and `next` advances.
   - **Valid page with unknown titles left over** (more than 4, or less room than unknown titles): the genre stays on that page, and `next` advances.
   - **Valid but empty page, or `page > total_pages`:** the genre resets to page 1, and `next` advances.
   - **Malformed response or HTTP/transport error:** the cursor stays put and `failures` goes up by 1. On the second failure in a row for the same genre and page, `next` advances and `failures` resets. A successful read resets `failures`.

   Each genre comes up every 12 days. Page 1 returns 20 rows, so draining it at 4 per visit takes about 60 days.
5. **Admission.** Intake calls `store.admit(token, ids, {threshold: 900, now, extraWrites})`, with `extraWrites` writing `[CONTROL, {genreIntake}]`,, described under the shared size limit. Existence, size and the writes all happen in one transaction, and the cursor is written even when nothing is admitted. A lost lease rejects both. Search's `admitMissing` uses `tx.create`, so if intake created a work record first, Search logs one admission warning and the title stays queued. No fix is needed.
6. **Headroom.** Intake follows the shared size limit below, with a lower threshold of 900 so trending and Search titles keep 50 slots to themselves. It also checks Browse against a full rewrite, because on any day ratings can reorder every shelf. The incremental `writes` and `bytes` from a publish only cover changed pages, so they can look safe on a quiet day.
   - After each successful publish, the worker records on the control document the page count (`pages`, already returned), the previous manifest's page count, and the total bytes of all built pages. The Browse planner returns that total alongside its incremental figure.
   - Intake runs only when `pages + previousPages + 1` is at most 360 (80% of 450 writes) and total bytes are at most 4 MiB (80% of 5 MiB).
   - If the last publish returned `overflow`, `no_publishable_cards` or `newer_page`, or the stats haven't been recorded yet, intake waits.
   - The stats are stored as `browseHeadroom: {status, pages, previousPages, totalBytes, at}`. A run that runs out of time before publishing leaves the previous numbers in place, so intake also waits when `at` is more than 36 hours old.

   This check applies to intake only.
7. **Display.** An admitted title enters Browse after its first complete refresh writes a show document. It appears in genre shelves with no readiness label until verified, and stays out of Ready to binge, as the current reader already does.

## Shared catalog size limit

Every path that adds a new show to the development catalog checks one limit before it writes.

- **Count.** The catalog size is the larger of `count()` on `catalogReadinessWork` and `count()` on `shows`. The work collection includes queued titles without a show document yet. The shows collection covers legacy shows that `seedLegacy` hasn't given a work record yet. Each count costs about one read.
- **Thresholds.** Ranking and Search stop admitting at 950. Intake stops at 900. Each path admits at most `min(requested, threshold - size)`. The 50 shows between 950 and Browse's limit of 1,000 cover the overshoot described below.
- **Decision logic.** A pure function in a new `functions/catalog-capacity.js`, `allowedAdmissions({ids, existing, workCount, showCount, threshold})`, returns the IDs to create. It returns none when `threshold` is null. Each store does its own reads in its own transaction and calls it:
  - **Catalog store.** A new `store.admit(token, ids, {threshold, now, extraWrites})`. `now` is required. In one driver transaction it checks the lease token, reads the work and show paths for each ID, counts both collections, then writes the allowed work records (`dueAt = now`) plus `extraWrites`. It returns `{admitted, refused, workCount, showCount, skippedReason}`, where `skippedReason` is null, `"catalog_full"` or `"count_failed"`. A lost lease throws `"Catalog worker lease lost"`, as `apply` does. `extraWrites` may also be a function that receives the result, so intake can write a cursor that depends on how many titles were admitted. The Firestore driver's transaction wrapper gets `count(collection)` through `tx.get(collection.count())`, which the installed SDK supports. The in-memory driver counts its entries; its transactions already run one at a time.
  - **Search.** `admitMissing` does the same reads inside the transaction it already runs.
- **Which paths are limited.** The ranking call in `runCatalogJob` uses `store.admit` with the 950 threshold instead of `enqueueNew`. Intake uses 900. Search uses 950. These are not limited:
  - `seedLegacy`, which keeps calling `enqueueNew` and only adds work records for shows that already exist;
  - `reconcileGap` and the change-feed writers, which only touch shows already in the catalog;
  - the verification campaign. Its list is fixed at 18 shows, and the 50-show margin covers it.
- **Where it applies.** `index.js` decides once whether this is the development project and passes the threshold in: `createSearchStore(db, {admissionThreshold})` and `runCatalogJob({..., admissionThreshold})`. In production it passes null, so admissions behave as they do today. The stores have no project knowledge, and emulator tests on `demo-*` projects pass a threshold directly. `DEV_PROJECT` moves out of `discover-verification.js` to a shared module.
- **Overshoot.** The worst case is 962, and this doesn't depend on how Firestore locks count queries:
  - Search admissions serialize with each other, because each one reads and writes the same budget document (`catalogSearchBudgets/newTitles`).
  - Only one job runs at a time, because of the lease.
  - A Search admission and the job can interleave. Both are capped by the same remaining room `R = 950 - size`, Search admissions see each other's commits, but the job's transaction may overlap several of them. Together they add at most `R + min(12, R)`, because Search is capped by its 12-per-six-hours budget. That's still under Browse's 1,000.
- **Count failures.** If a count fails, admit nothing and don't throw:
  - Ranking reports `skippedReason: "count_failed"`. The ranking still publishes.
  - Search returns quietly, as it does when the catalog is full, so a full catalog doesn't log a warning on every cold search.
  - A lost lease still throws, as it does today.

**When the catalog is full:**

| Path | Behavior |
| --- | --- |
| Ranking | Unknown trending and popular shows aren't queued. They still appear on the Discover page through the ranking metadata fallback that already exists (`publishDiscoverPage` in `catalog-store.js`), without a readiness label. This covers only the first 24 ranked shows, and the fallback metadata has no genres. They don't enter genre shelves, but one can still fill one of Browse's two Featured slots as a blocked card (`featureCards` in `discover-browse.js`). |
| Search | Results come back as usual. Missing titles aren't queued, so they show "Readiness unconfirmed", the same as when the Search admission budget runs out today. |
| Intake | Skipped with `skippedReason: "catalog_full"`. If this run's ranking admission already counted 900 or more, no request is made and the cursor stays put. If the counts weren't available, the request is made and the in-transaction check refuses the titles, but the cursor still moves. |

The run report's `admissions: {admitted, refused, skippedReason, workCount, showCount}` records ranking refusals. Search logs `{status, admissionsRefused}` at info level when the catalog is full or a count fails, with no IDs, titles or query text. The run report includes `workCount` and `showCount` separately, and the worker logs a warning once size reaches 900. Work records for shows that never get a show document, such as titles TMDB returns 404 for, count toward the size forever. Reporting both counts makes that gap visible.

Once the limit is reached the development catalog stops growing. Freeing room needs a removal policy, which is a separate decision.

## Out of scope

Production projects and Release builds. Changing the schedule, the 100-request budget, the 30-title limit or verification rules. Removing shows. App or Firestore rule changes; the phone reads the same published pages.

## Security and data

No new trust boundary. The TMDB key stays a bound function secret. IDs go through the existing `validID` check, and only IDs are stored. The cursor, publish stats and admissions stay in server-only control and work documents. Clients still can't list or write the catalog.

## Observability

Add `intake` to the run report: `{ran, skippedReason, genre, page, returned, totalPages, alreadyKnown, admitted, workCount}`. `ran` means a TMDB request was attempted. Also report the oldest due `dueAt` (`oldestDueAt`, the queue age). For titles on their first pass, report the total requests they used (`firstPassRequests`) and how many there were (`firstPassTitles`), without IDs. For the first two weeks, watch admissions per day, queue age, how long admitted titles wait for their first refresh, how many reach verified, requests per run, and Browse writes and bytes.

Queue age matters because unconfirmed finale checks give up after 3 days (`catalog-schedule.js`). If the queue falls more than about 3 days behind, airing shows lose finale confirmation. The spare-capacity gate is meant to prevent that, and queue age shows whether it does.

## Errors

| Case | Behavior |
| --- | --- |
| HTTP error, timeout or malformed body | Admit nothing, count a failure and keep the cursor. After two failures in a row, move to the next genre. The run's refreshes are already done. |
| 429 | Same as above. The rest of the run makes no more TMDB requests, as today. Only publishing remains, and it doesn't call TMDB. |
| Valid empty page or past the last page | Reset that genre to page 1 and move to the next genre. |
| Admission transaction throws (not a lost lease) | Intake reports `admit_failed`, counts a cursor failure, and the publishes still run. |
| Lost lease | The token check rejects admissions and the cursor together. The next run repeats the same genre and page. |
| Above a headroom limit, or publish stats missing | No request. Report `skippedReason`. |
| A count query fails | Admit nothing and don't throw. Ranking reports `count_failed` and still publishes. Search results still return. Intake reports `count_failed` and counts it as a cursor failure, so the same page is retried and the genre moves on after two failures in a row. |
| The ranking admission transaction throws (not a count error) | Under the size limit, ranking reports `admit_failed` and still publishes the new ranking. A lost lease still fails the run at the next lease-checked write. Without a limit, behavior is unchanged. |
| Verification campaign configured | The regular job doesn't run, so intake doesn't either. |

## Tests

Each test below should fail if the behavior were wrong. No network access in any test.

- `nextGenreCursor`: per-genre pages survive a full rotation of 12, the page wraps after 5, an empty valid page resets and advances, two failures in a row advance, and a success resets `failures`.
- `allowedAdmissions`: uses the larger of the two counts, admits exactly `threshold - size` when fewer slots remain than requested, skips IDs that already exist, and admits nothing at or above the threshold or when `threshold` is null.
- `store.admit` (memory driver): skips IDs known in either collection, stops at the threshold, writes `extraWrites` when it admits nothing, and leaves both admissions and extra writes unchanged after the lease token changes.
- `nextGenreCursor` with partial room: 3 unknown titles and room for 2 keeps the genre on the same page.
- Ranking: at 948 with 5 unknown trending IDs, the run queues 2. The Discover page still lists all 5 with ranking metadata. A failing count queues none, reports `count_failed`, and the Discover page still uses the new ranking.
- `seedLegacy` still queues existing shows when the catalog is at 950.
- Search (emulator): at 950, a cold search returns results and creates no work records. At 946, a search with 4 missing titles creates all 4.
- Job tests with the in-memory store and a fake source:
  - With 30 or more due titles, the run makes no `/discover/tv` request.
  - With a short backlog, intake admits up to 4, and a title admitted in run 1 is refreshed in run 2.
  - A 429 on the intake request leaves that run's completed refreshes and the Browse publish intact.
  - Recorded worst-case Browse writes above 360, or a last publish that overflowed, stop intake.
  - No intake settings passed (flag off or not development): no request.
  - No threshold passed: ranking admissions behave as they do today.
- Before deploying, replay one run against the development export with a fake source and record total requests. **Pending:** there's no export in the repository. Read `tmdbRequests` from the first scheduled runs instead, before turning intake on.

## Phases

| Phase | Owner | Write scope | Done when |
| --- | --- | --- | --- |
| 1 | backend_engineer | New `functions/catalog-capacity.js` (`allowedAdmissions`), `functions/catalog-store.js` (`count` in both drivers, `store.admit`), `functions/search-store.js` (`admitMissing`), the ranking call in `functions/catalog-job.js`, `functions/index.js` (threshold injection, shared `DEV_PROJECT`) | Size-limit, ranking, `seedLegacy` and Search tests pass with `npm --prefix functions test`. Ships on its own, before intake |
| 1b | backend_engineer | Publish-stats recording in `functions/catalog-store.js`, `functions/discover-browse.js` (total bytes) and `functions/catalog-job.js` | Stats appear on the control document after a publish. Ships with phase 1 |
| 2 | backend_engineer | `functions/catalog-source.js` (`discoverGenre`), new `functions/genre-intake.js` (`nextGenreCursor`) | Cursor tests pass. Starts after phase 1 merges |
| 3 | backend_engineer | `functions/catalog-job.js` (intake gate, call site, report), `functions/index.js` (flag and intake settings) | Job tests pass |
| 4 | qa_engineer | `functions/test/catalog-capacity.test.js`, `functions/test/genre-intake.test.js`, `functions/test/catalog-job.test.js`, Search emulator test, offline replay | Tests written before or alongside each phase, without editing the same files at the same time. Replay request totals recorded |
| 5 | You | Development deploys | Separate approval for each: the size limit first, then intake |

## Rollout

1. Deploy phases 1 and 1b to development first, with separate approval. Check that `workCount` and `showCount` in the run report match the stored counts, that Browse still publishes, and that worst-case publish stats are recorded.
2. Define `CATALOG_GENRE_INTAKE` with `defineBoolean(..., {default: false})`. firebase-tools 15.6.0 still demands a dotenv value in non-interactive deploys, whatever the default, so `.env.bingeable-b8e5e` carries `CATALOG_GENRE_INTAKE=false` until intake is turned on. A deploy to any other project needs its own value too. `index.js` also requires the `DEV_PROJECT` check, so the flag has no effect elsewhere.
3. Turn intake on in development with separate approval. Watch five scheduled runs: request totals, admissions, queue age, catalog size, and that Browse still publishes.
4. Rollback: set the intake flag to false. Admitted titles stay as ordinary catalog entries. Rolling back the size limit restores today's unlimited ranking and Search admissions.

## Decisions

- **Catalog-size policy: shared limit (decided December 5).** All admission paths in development share one size limit, described above. A removal policy remains a separate, later decision.
- **Verification campaign exempt (December 5).** Its fixed list of 18 shows isn't limited. The 50-show margin covers it.
- **Count failures skip admission (December 5).** A failed count admits nothing and doesn't throw, so the ranking still publishes.
- **Browse headroom uses the worst case (December 5).** Intake checks a full rewrite of every shelf page, not the last publish's changed pages.

## Open questions

- **Removal.** Once the development catalog reaches 950 it stops growing. At up to 48 Search admissions a day plus trending churn, that could happen within weeks of intake starting. A way to remove shows will be needed eventually.
- **The three-show cap (resolved December 5).** No such cap exists. The scheduled runs on December 4 and 5 reported `attempted: 3` because only 3 titles had due work. Verified titles park until the change feed marks them, so the daily backlog is small. Intake keeps 4 titles per run.
- **Rate.** Whether 4 per run is sustainable depends on real requests per run. No scheduled run has been observed since the deploy. The spare-capacity gate limits the risk, but the first runs' `tmdbRequests` should be read before turning intake on.
