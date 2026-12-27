# Firebase backend (Auth + Firestore)

This project stores signed-in library records in:

- `users/{uid}/library/{showId}`

## Run the iPhone app

The current Xcode build phase declares both Firebase configuration files as inputs. Place the two Apple app configuration downloads in `bingeable/` with these names. Git ignores both files.

| Build | Local filename | Firebase project |
| --- | --- | --- |
| Debug | `GoogleService-Info-Dev.plist` | `bingeable-b8e5e` |
| Release | `GoogleService-Info-Prod.plist` | `bingeable-prod` |

Open `bingeable.xcodeproj`, select an iPhone simulator, and run the `bingeable` scheme. The shared Debug scheme points Auth and Firestore at the local emulators below.

## Local emulator run

1. Install Firebase CLI (`firebase-tools`).
2. From the repo root, start emulators:

```bash
firebase emulators:start --only auth,firestore
```

3. In Xcode Scheme > Run > Arguments > Environment Variables, set:

- `FIREBASE_AUTH_USE_EMULATOR=1`
- `FIREBASE_AUTH_EMULATOR_HOST=127.0.0.1`
- `FIREBASE_AUTH_EMULATOR_PORT=9099`
- `FIRESTORE_USE_EMULATOR=1`
- `FIRESTORE_EMULATOR_HOST=127.0.0.1`
- `FIRESTORE_EMULATOR_PORT=8080`

## Test rules

Run the functions and Firestore rules tests against the local emulators from the repository root:

```bash
firebase emulators:exec --project demo-bingeable --only auth,firestore "npm --prefix functions test && node firebase/library-rules.test.cjs && node firebase/profile-rules.test.cjs && node firebase/password-reset-rules.test.cjs && node firebase/email-confirmation-rules.test.cjs && node firebase/season-alerts-rules.test.cjs && node scripts/migrate-usernames.test.cjs"
```

The files run with plain `node` because `node --test` can loop forever on Node 22 ([nodejs/node#62693](https://github.com/nodejs/node/issues/62693)). For the same reason `npm test` starts each functions test file on its own (`functions/test/run.cjs`) and stops one that takes more than 5 minutes.

`profile-rules.test.cjs` covers the profile fields on `users/{uid}`, the photo at `users/{uid}/profile/photo`, username claims in `usernames/{name}` and the account deletion marker in `deletions/{uid}`. `password-reset-rules.test.cjs` checks that clients can't read, list or write the password reset records or `config/passwordReset`. `email-confirmation-rules.test.cjs` does the same for the email confirmation records, `accountChanges` and `config/emailConfirmation`. `season-alerts-rules.test.cjs` does the same for the phones in `alertDevices`, their used keys and limits, the followed shows in `alertShows`, their schedule and `config/seasonAlerts`. `migrate-usernames.test.cjs` covers the username migration script. It needs the functions dependencies installed (`npm --prefix functions ci`).

## Deploy rules/indexes

```bash
firebase deploy --only firestore:rules,firestore:indexes
```

## Unique usernames

Each username has a `usernames/{name}` document holding `{uid, createdAt}`. The app adds `username` to `users/{uid}` and creates that document in one transaction, and the rules accept the pair only together. A client can't change or delete either one afterwards. A signed-in, non-anonymous user can `get` a name to check it: a free name returns not found, the caller's own name is readable, and a name held by someone else is denied.

A new username is 3 to 20 characters of `a-z`, `0-9` and `_`. It starts with a letter, doesn't end with `_`, has no `__`, and isn't on the reserved list in `firestore.rules`. Usernames set before claims existed keep their original `^[a-z0-9_]{3,20}$` check until the migration below has run.

### Migrating existing usernames

`scripts/migrate-usernames.cjs` reads every `users` document, earliest `createdAt` first. For each username that passes the new-name check and is free, it creates `usernames/{name}` with `{uid, createdAt, migrated: true}`. It removes `username` from the profile when the name fails the check or an earlier account already holds it, so the app asks that account for a new one. The script uses the Admin SDK from the functions dependencies, and a second run makes no further changes.

| Flag | Effect |
| --- | --- |
| `--project <id>` | Required. The Firebase project to read. |
| `--apply` | Writes the changes. Without it the script is a dry run and writes nothing. |
| `--verbose` | Lists each account's uid, username and outcome. Without it the output is counts only. |
| `--allow-prod` | Required as well as `--project bingeable-prod`. |

The script talks to the Firestore emulator when `FIRESTORE_EMULATOR_HOST` is set. Otherwise it uses Application Default Credentials for the named project.

```bash
# Dry run, counts only
node scripts/migrate-usernames.cjs --project bingeable-b8e5e
# Write the changes
node scripts/migrate-usernames.cjs --project bingeable-b8e5e --apply
```

### Rollout order

Do these in order for each project, development first. Each step against `bingeable-b8e5e` or `bingeable-prod` needs approval, and production needs its own.

1. Deploy the rules: `firebase deploy --only firestore:rules --project <id>`.
2. Run the migration as a dry run and check the counts.
3. Run it again with `--apply`.
4. Release the app version that claims usernames.

Once the rules are deployed, older app builds can't save profile changes until they update.

## Settings per project

The rules and indexes are the same in every project. What differs is in one table, `functions/catalog-projects.js`: how often the catalog job works, how much each run does, which features are on, and the request limits. The values are in code, so an environment file can't raise them.

| Setting | Development | Production | Any other project |
| --- | --- | --- | --- |
| Publish the genre shelves (`publishBrowse`) | yes | yes | no |
| Catalog runs per day (`runsPerDay`) | 4 | 4 | 1 |
| Shows per run (`titles`) | 60, or fewer with `CATALOG_SYNC_LIMIT` | 60 | 30 |
| TMDB requests per run (`requests`) | 200 | 200 | 100 |
| Popular shows are added below this catalog size (`rankedAdmissionLimit`) | 950 | 950 | none added |
| Shows found through Search are added below this size (`searchAdmissionLimit`) | 950 | none added | none added |
| Captions backed by each show's own refresh (`showEvidence`) | `CATALOG_SHOW_EVIDENCE` | on | off |
| On-screen shows may finish a long refresh within the run (`continueVisible`) | `CATALOG_CONTINUE_VISIBLE` | on | off |
| Genre intake (`genreIntake`) | `CATALOG_GENRE_INTAKE` | off | off |
| Mark saved show pages TMDB lists as changed (`detailChangeInvalidation`) | `DETAIL_CHANGE_INVALIDATION` | on | off |
| Change-feed measurement (`feedMeasure`) | `CATALOG_FEED_MEASURE` | off | off |
| Verification campaigns (`verificationCampaign`) | `DISCOVER_VERIFICATION_CAMPAIGN` | off | off |
| Search limits (`searchLimits`) | see Search limits | see Search limits | see Search limits |
| Show Detail limits (`detailLimits`) | see Show Detail limits | see Show Detail limits | see Show Detail limits |

A name in capitals is a setting in the dotenv files. Only development has any: elsewhere the dotenv value isn't read. In the code these are marked `SWITCH`, except `CATALOG_SYNC_LIMIT`, which `titleSetting` allows.

A project gets a column only when its ID matches exactly. An unknown, misspelled or missing project ID gets the last column and logs `Project has no catalog settings; using the closed ones` when an instance starts.

### Changing a setting

1. Edit the project's column in `functions/catalog-projects.js`. For the refresh rate, change `runsPerDay` (1, 2 or 4), `titles` or `requests`.
2. Update the expected values in `functions/test/catalog-projects.test.js` and run the tests.
3. Deploy the functions that read it, by name: `syncCatalogScheduled` for the job settings, `searchCatalog` for the Search settings, `showDetail` for the Show Detail limits. `showEvidence` needs `syncCatalogScheduled`, `searchCatalog` and `showDetail`.

Every column is checked when the file loads. A missing, extra or invalid setting stops the functions from loading, and so does a number above the fixed ceilings at the top of the file (`RUN_CEILING`, `SEARCH_CEILING` and `DETAIL_CEILING`). Going past a ceiling means changing the ceiling and the setting together. Keep admissions below 1,000, because the shelves can't be published above that many shows.

To change production's `newInstallShare`, edit it in `PRODUCTION_SEARCH_LIMITS` and `OPEN_DETAIL_LIMITS`, then deploy `searchCatalog` and `showDetail`.

## Catalog job

The `syncCatalogScheduled` function in `us-central1` is scheduled every 6 hours (00:00, 06:00, 12:00 and 18:00 UTC). Development and production work at every slot. Any other project works only at 12:00 UTC; its other slots return before reading Firestore or calling TMDB and log `Catalog run skipped outside this project's slots`. A manual **Force run** from Cloud Scheduler counts as the slot it falls in, so in development and production it works at any time. When deployed, it publishes completed evaluations to the `readiness` field on `shows/{showId}`. The summary records the series lifecycle, verified season numbers and poster label. `verifiedSeasonCount` counts the seasons the evidence proves complete. `fullSeasonCount` is null while the exact total is unknown. If an ongoing show’s evidence expires, its count of fully aired seasons stays unconfirmed until a run has enough requests left to recheck it.

In development and production each run refreshes up to 60 shows and makes up to 200 TMDB requests. A show's seasons are fetched in batches: one request covers up to 20 seasons and about 400 episodes, and a show gets at most two batches per run before the rest waits for the next run. A batch that is too large is split in half and each half retried, and a season that TMDB leaves out of a batch (or returns without a usable ID) is requested again on its own. Both are extra requests, and all of a show's season requests in one run share a limit of 25; when it runs out, the show continues in the next run. Each run also queues up to 100 older show records that have no queue entry yet, using Firestore reads only.

The run report logged after each run includes these counts, which never include show IDs or titles: `feedRequests` (change-feed pages requested), `recheckRequests` (per-show change histories), `changeSlotsUsed` (changed shows picked ahead of the due order), `seasonBatchRequests`, `seasonsFetched`, `batchSplits`, `maxBatchBytes` (largest batch response, decompressed) and `missingAppendedSeasons`. It also records `titleLimit` and `requestLimit` (the caps this run used), `durationMs` (the handler's elapsed time) and `tmdbThrottled` (true once TMDB answered 429, after which the run makes no more requests). Two fields are the exception and carry TMDB show IDs. Its `errors` list logs a failed refresh as `Refresh failed for show <id> (<code>)`. `refreshFailures` lists up to 10 failed refreshes per run as `{id, code, phase}`. `phase` is the step that failed: `history`, `show`, `seasons`, `readEvidence` or `publish`. `code` comes from a fixed list, and the error's own message is never logged:

- a coded source error, such as `TMDB_TIMEOUT`, `TMDB_TRANSPORT`, `TMDB_RESPONSE_TOO_LARGE`, `SEASON_BATCH_TIMEOUT` or `SEASON_BATCH_MISMATCH`;
- `HTTP_<status>` when TMDB itself answered with that status;
- one of the job's own failures: `INVALID_SERIES_INVENTORY`, `INVALID_SEASON_NUMBERS`, `MISSING_STAGED_EVIDENCE`, `BUDGET_EXHAUSTED` (the run's request budget was spent) or `LEASE_LOST`;
- `STORE_ERROR` for any other error that carries a status or numeric code, such as a Firestore error;
- `UNKNOWN` for anything else.

When TMDB first answers 429, the job also opens the shared TMDB breaker described under Search limits, so Search and Show Detail stop calling TMDB for 10 minutes too. It logs `Catalog job opened the shared TMDB pause`, or `Catalog job could not open the shared TMDB pause` with an error `code` if the write failed; the run carries on either way.

Popular shows are added until the catalog reaches 950 (`rankedAdmissionLimit`). From then on the run still refreshes and publishes, and `admissions.refused` counts the shows it turned away. From 900 the job logs `Catalog is nearing its size limit` with `workCount`, `showCount`, `refused` and `admissionThreshold`. Nothing removes old shows from the catalog.

Where the shelves are published, `browseCatalog.captions` reports on the cards people see first: Featured plus the first 8 cards of each shelf, each title counted once. It isn't part of any published page. `visible` counts those cards, and `shown` the ones with a caption. Each card without a caption is counted under the first reason that applies:

- `window`: a listed change hasn't been checked yet;
- `pendingRefresh`: a relevant change is waiting for a refresh;
- `recheck`: an edit arrived during a gap repair;
- `cutoff`: the evidence is older than the last change-feed gap;
- `expired`: neither the feed heartbeat nor the show's own evidence is recent enough;
- `notAdopted`: the show has no second-version summary, or its evidence predates it;
- `other`: anything else, such as a summary that fails validation.

`windowAgeMaxHours` and `windowAgeMedianHours` give how long the windowed cards have waited since their window was set. `windowAgeUnknown` counts windowed cards whose `windowAt` is missing (the window was set before it was recorded), malformed or in the future. To support this, each `catalogReadinessWork/{id}` document records `windowAt` when a change window is first set, and `lastCheck = {through, at}` each time the window is checked. `through` is the last listed day the check covered, or null if the window's end isn't a valid day. Checking a window also clears `windowAt`.

Each change-list page is read as a stream capped at 2 MiB. A larger page counts as an invalid page and is fenced like any other.

With `CATALOG_FEED_MEASURE=true`, development runs also measure the change feed for the gap-recovery work. The measurement only logs; it sets no windows and never moves the feed cursor:

- `feedMeasure.windowsSet` counts the shows a change listing hid this run. `feedMeasure.rewindowed` counts those already checked through the listed day (`lastCheck.through`).
- After both publishes and before the lease is released, the 12:00 run reads yesterday's list again (`settle`). The 18:00 run reads it once more (`retry`), but only if the 12:00 settle didn't confirm the day, or didn't run, finish or get recorded. It then reads the day before yesterday (`reread`). These shadow passes use only requests the run left over: at most 25 pages per run, and only while 42 seconds remain before the run's deadline.
- Each pass is logged in `feedPasses` as `{day, kind, pages, consistent, confirmed, stopped, totalResults: [min, max], distinctIDs, knownListed, maxObserved, ageSeconds: [min, max], date}`.
  - `consistent` means every page was read and the pages agree with each other.
  - `confirmed` also needs the pass's distinct IDs to number at least `maxObserved`, the largest total ever seen for the day (rules 2 and 3 of the gap-recovery spec).
  - `stopped` says why the pass ended: `complete`, `page_cap`, `no_requests`, `no_time`, `invalid_page`, `page_out_of_range`, `invalid_json`, `http_error` or `request_failed`. A retry the 12:00 settle made unnecessary is logged with `stopped: "not_needed"`, no pages, and `consistent` and `confirmed` null.
  - `knownListed` counts the listed shows the catalog tracks. For a full day that lookup takes about 100–130 sequential Firestore `in` queries.
  - `ageSeconds` and `date` come from the list's `Age` and `Date` headers.
- `catalogJobs/sixHour.feedMeasure` keeps, for each of the newest 4 days, the largest `total_results` seen on any valid change-list page, from both the regular reader and the shadow passes. A page counts only if it agrees with itself: at most 100 results per page, no results exactly when there are no pages, and 100 rows on every page but the last. The value is only ever raised. `feedMeasureSettled` records, for the same 4 days, whether the 12:00 settle confirmed the day; once true, it stays true. Both are written once per run, after the passes, in one transaction fenced by the lease. A failed write is counted in `feedMeasure.maxObservedFailures` and fails nothing else.
- `feedMeasure.rejectedPages` counts the change-list pages, from the regular reader and the shadow passes, that were read and parsed but left out of `feedMeasure`. Each goes under one reason: `malformed` (the rows, IDs, page number or totals are unusable), `cap` (over 40 pages or 4,000 results), `zero_mismatch` (no pages but some results, or the reverse), `over_total` (more results than the pages can hold, or more rows than results) or `not_full` (an earlier page without exactly 100 rows, or a last page over 100). A day TMDB reports as 1 page with 0 results counts as `zero_mismatch`, so an empty day is never confirmed. If these counts keep rising, `maxObserved` and `confirmed` are built on fewer pages than were read, so look at them before trusting the Phase 2 numbers.

With `showEvidence` on (always in production, through `CATALOG_SHOW_EVIDENCE=true` in development), the job stops treating TMDB's change list as complete. A caption is then backed by the show's own last refresh, and the list only brings a refresh forward. Three functions read it, `syncCatalogScheduled`, `searchCatalog` and `showDetail`, because Discover, Browse, Search and the recommendations share one fence; deploy all three, by name, when you change it. While it is on:

- **Fence.** A caption is shown while the show's last refresh (`readinessV2.sourceObservedAt`) is inside its tier's lease, and `expiresAt` is the earlier of publish time plus 48 hours and the end of the lease. The change window, the gap cutoff (`lastChangeGap`) and the feed heartbeat (`feedCurrent`, `feedHealthyThrough`) aren't read. A pending refresh (`forceSeasonRefresh`, `dirtySeasons`, `stage.recheckThrough`), evidence older than proof version 2 and a missing second-version summary still hide the caption. A lease that can't be worked out counts as run out.
- **Tiers.** Worked out from the stored show document as of its last refresh, by UTC day:

  | Tier | Rule | Refreshed every | Lease |
  | --- | --- | --- | --- |
  | `airing` | Next episode dated no later than 7 days after the refresh (a date already past counts too), or last air date within 7 days before it | 24 hours | 48 hours |
  | `open` | Not airing, and not ended or canceled | 7 days | 9 days |
  | `closed` | Not airing, ended or canceled, and no next episode date | 30 days | 32 days |

  A status or date the code can't read never makes a show `closed`.
- **Schedule.** Every published refresh sets `dueAt` to the earlier of the finale schedule and the last refresh plus the tier's interval, so no show is left without one. A sweep checks 200 shows per run in document-ID order (`catalogJobs/sixHour.scheduleSweep`) and gives a time to any show that has none, or has one later than its age allows. A show on a failure retry keeps its retry time, unless it has none or one more than 7 days away; the sweep gives those a time too. A show TMDB answers 404 for is retried after 6 and 12 hours, then once a week.
- **Order.** Up to half of a run's shows come from the cards people see first: the ranked 24 and the list saved at the last browse publish (`catalogJobs/sixHour.browseVisible`, at most 600 IDs), oldest `dueAt` first. A show on screen with no `dueAt` counts as due. The rest of the run takes the oldest due shows. A listed show gets no slot of its own.
- **Change list.** Only finished UTC days are read, each page once unless the write that records it fails (the next run then asks for that page again), from 6 hours after the day ends and at most three days back (`catalogJobs/sixHour.hintFeed = {day, page, tries}`); today's list is never read. A listed show is checked no sooner than 24 hours after its last refresh, and not at all if a check made after the day settled already covered it. A listed show that is on a failure retry is marked but keeps its retry time. Rows without an ID are dropped. Pages that disagree are counted and ignored: no gap is recorded and no day is replayed. A day ends at its last page (40 at most) or at the first page with no usable ID. A page that fails is asked for once more in the next run, then its day is skipped.
- **Seasons.** A stored season copy is read again at a refresh if it would be more than 14 days old by the show's next one. So `open` and `closed` shows re-read their seasons at each scheduled refresh, and only an `airing` show, or a show refreshed early, reuses a recent copy.
- **Off while it is on.** The gap repair scan, the shadow passes and the `CATALOG_FEED_MEASURE` counters don't run, whatever that switch says. `detailCoverageFrom` and `detailCheckedThrough` are set to null, so Show Detail falls back to its 7-day rule for finished shows; changed shows are still marked.

The run log gains counts under fixed names, never IDs or TMDB text:

- `hints`: `requests`, `pages`, `days` (days finished), `daysSkipped`, `failedPages`, `droppedRows`, and `totals`, which gives `{day, min, max, distinct}` of the valid `total_results` values seen for up to 4 days.
- `evidence`: `visibleSlotsUsed`, `rescheduled` (shows the sweep gave a time) and `failingAttempted` (shows attempted after three or more failures in a row).
- `browseCatalog.evidence`: `tiers` (stored shows by tier) and `expired` (shows whose lease has run out). `browseCatalog.captions.window` and `.cutoff` stay 0.

Four fixed strings can appear in `errors`, and any of them turns the run log into the "requires follow-up" warning:

- `Change list day skipped`: a page failed in two runs, so the rest of that day's list was not read.
- `Change hints unavailable`: a storage error stopped the hint reader. The cursor did not move, and the next run asks for the same page.
- `Schedule sweep unavailable`: a storage error stopped the sweep. Its position did not move.
- `Visible lane unavailable`: a storage error stopped the on-screen lane. The run took the oldest due shows instead.

In the last three cases the rest of the run, including both publishes, still happens. A run that has lost its lease stops instead.

To roll back, set `CATALOG_SHOW_EVIDENCE=false` in development, or `showEvidence: false` in production's column, and deploy the same three functions by name. The first run with it off finds `hintFeed`, records a change-feed gap through its own start time and removes `hintFeed`; if that write fails the run stops and the next one tries again. Captions then hide and come back as the gap repair reaches each show or its next refresh comes due, whichever is first: within a day for airing shows, a week for other ongoing ones, and up to about a month for finished ones, more slowly if the daily caps are the limit. The old reader picks up at the day of the last run made with the switch on. The old behaviour returns with its known flaw: a list-wide gap hides captions again. Don't run a verification campaign while the switch is on; it publishes with the old fence.

With `showEvidence` off, a verified ended series keeps its full-series label without routine rechecks. A relevant source change triggers a recheck. If the worker detects a gap in TMDB’s change feed, it records the gap and scans up to eight catalog titles per run, saving its place. As it reaches titles whose evidence predates the end of the gap, it clears their readiness claims and queues them for rechecking within the usual run limits.

Run the offline tests from the repository root with Node 22:

```sh
npm --prefix functions test
```

The job test uses the bundled episode capture and an in-memory catalog. It prints the labels for Breaking Bad and Severance. This test requires neither a TMDB key nor a Firebase emulator.

The catalog worker keeps up to 24 ranked shows in `catalogPages/discover-v1`. In development and production it also builds genre shelves from stored shows, with no additional TMDB requests. The `catalogPages/discover-v2` manifest lists the content digest of each shelf page. Changed pages replace the previous contents at the same paths. The shared build supports up to 1,000 show documents. Overflow preserves the last complete catalog. Guests and signed-in viewers can `get` the public manifest, shelf pages and `discover-v1`. Catalog queries, private records and writes remain restricted to the backend.

To try the Firestore reader in a Debug build, start the local emulator as described above and set `DISCOVER_USE_FIRESTORE=1` and `FIRESTORE_USE_EMULATOR=1` in the Xcode Run scheme. Discover checks the manifest every six hours or on pull-to-refresh. It uses `discover-v1` if the manifest is unpublished. On a refresh error it keeps saved content and offers Retry without calling TMDB. Discover hides a readiness label when its evidence expires. At 48 hours after manifest publication, all remaining labels and the “Ready to binge” shelf are hidden until a fresh manifest arrives.

## Search limits

`searchCatalog` limits how many cache misses reach TMDB. A cache hit costs nothing and is never refused by these limits. A miss is refused first if this instance remembers a recent refusal of the caller's pool or the shared TMDB breaker is open. Otherwise it has to pass the caller's network, /48 and install limits and the app-wide budget, and the TMDB rate limit applies when it calls TMDB. The values are in `functions/catalog-projects.js` (see Settings per project).

| Limit (misses only) | Development | Production | Any other project |
| --- | --- | --- | --- |
| Per network bucket, per minute | 20 | 10 | 10 |
| Per network bucket, per hour | 120 | 45 | 45 |
| Per IPv6 /48 bucket, per hour | 360 | 135 | 135 |
| Per verified install bucket, per hour | 60 | 30 | 30 |
| App-wide, per hour | 600 | 600 | 300 |
| App-wide, per UTC day | 5,000 | 5,000 | 3,000 |
| New-install share of the app-wide hour and day totals | 25% | 50% | 25% |
| Unverified share of the app-wide hour and day totals | 25% | 25% | 25% |
| Budget shards | 10 | 10 | 10 |
| TMDB calls per instance | 2.5 a second, 2 in flight | 1 a second, 2 in flight | 1 a second, 2 in flight |
| TMDB 429 breaker | 10 minutes | 10 minutes | 10 minutes |

A caller's network is its IPv4 address or its IPv6 /64. An IPv6 caller also counts against the /48 its /64 belongs to; an IPv4 caller has no such second limit. A network, /48 or install bucket is the first 3 hex characters of a hash, so there are 4,096 of each and callers that land in the same bucket share its allowance. A verified caller whose sign-in is under 24 hours old counts against the new-install share. A caller without a verified ID counts against the unverified share, whatever its token claims. Established callers have no share of their own and can use whatever the other two leave.

### Which limits a project gets

`functions/index.js` logs the choice once when an instance starts: `Search limits` with `profile` (`development`, `production` or `closed`) and `shards`. Tests can pass their own limits to the store. `validateSearchLimits` refuses anything above `SEARCH_CEILING`, and `breakerMs` must be between 10 minutes and 1 day.

Search adds shows it finds to the catalog only in development. Elsewhere it answers the search and leaves the catalog as it is.

### Firestore documents

All of these are server-only.

- `catalogSearchBudgets/client-<3hex>`: the network bucket. `window` and `count` are the minute; `hourWindow` and `hourCount` are the hour.
- `catalogSearchBudgets/wide-<3hex>`: the /48 bucket, for IPv6 callers only. `window` and `count` are the hour.
- `catalogSearchBudgets/install-<3hex>`: the install bucket. `window` and `count` are the hour.
- `catalogSearchBudgets/upstream-shard-<i>`, with `i` from 0 to 9: one tenth of the app-wide budget. Fields are `hourWindow`, `hourCount`, `newHourCount`, `unverifiedHourCount`, `dayWindow`, `dayCount`, `newDayCount` and `unverifiedDayCount`. A window older than the current one counts as 0. Shard `i` gets `floor(total / 10)` of each total, plus one for the first `total % 10` shards, so the shares add up to the total exactly. The new-install and unverified counts have their own caps in each shard.
- `catalogSearchBudgets/upstream` and `upstream-new`: the old app-wide counters. The code no longer reads them. They stay in place so a rollback finds them, and nothing needs to delete them.
- `catalogSearchCache/<hash>`: cached results and leases, as before. Entries a request has finished now also carry a `settledBy` field, the token of the request that wrote the result. If a write's outcome is unknown and the request retries it, the retry sees its own token and reports success instead of failing.
- `catalogDetailBudgets/breaker`: the shared TMDB breaker, described below.

A miss starts at a random shard and tries up to three, one transaction each. A refusal by the caller's own limits (network, /48 or install) ends there, and counts nothing. For an IPv6 caller the /48 limit adds one read to each transaction that checks the limits and one write to an admitted miss. A full shard commits nothing and the next one is tried, so a refusal for the app-wide hour or day needs three full shards in a row and mostly appears near the end of a window. After every shard it tried has refused a pool (`upstream`, `upstreamDay`, `newInstall` or `unverified`), that instance refuses the same pool again without opening a transaction, at the cost of one read. The memory lasts 5 seconds or until the refusing window ends (the next hour, or the next UTC day for `upstreamDay`), whichever comes first. It is checked before the network, /48 and install limits. Each of those requests still counts as a refusal in the logs, so a burst of identical `Search budget refused` counts can come from one exhausted budget.

### Shared TMDB breaker

`catalogDetailBudgets/breaker` holds one field, `retryAt` (epoch milliseconds). When TMDB answers a search with 429, Search sets `retryAt` to 10 minutes ahead and never shortens a longer opening. Show Detail uses the same document and the same helpers (`readTMDBBreaker` and `tripTMDBBreaker` in `functions/show-detail-store.js`), so a 429 seen by either function stops TMDB misses in both. The catalog job opens it too when TMDB answers one of its requests with 429. Search ignores a `retryAt` more than 10 minutes and 60 seconds ahead, which a real trip never writes, so a bad value can't block misses indefinitely. Show Detail still honors such a value. To stop Search's TMDB traffic, use the kill switch (see Rollback and emergency stop), not a long `retryAt`: Search would ignore it and Show Detail would be stopped instead. While `retryAt` is in the future, a Search miss is refused with reason `breaker` before it spends any budget, and cache hits are still served. The catalog job opens the breaker but doesn't read it, so a run can still call TMDB while it is open. A request refused for the TMDB rate limit or the breaker releases its lease at once, with no backoff, so a repeat of the same query gets a fresh claim and, if the cause is still there, another 429 rather than a 503. The refused miss stays counted against the budgets.

### Status codes and Retry-After

Search refusals answer `429` with `{"error": "Search limit reached"}`. The response never says which limit applied, and `Retry-After` is jittered so it doesn't give away when a window resets.

| Case | Status | Retry-After (seconds) |
| --- | --- | --- |
| Per-network minute limit | 429 | The time to the next minute (at most 60), plus 1 to 10 |
| TMDB rate limit (a miss waited 1 s for a slot) | 429 | 1 to 5 |
| Network hour, /48 hour, install, app-wide hour or day, new-install or unverified share | 429 | 60 to 300, never the exact time left in the hour or UTC day |
| Breaker open | 429 | 60 to 300 |
| Backoff after a failed fill of the same query | 503 | What remains of the 5 s backoff, 1 to 5 |
| Another request's fill didn't finish in time | 503 | 2 |
| Firestore still failing after retries, retry budget spent, or TMDB failed without a 429 | 503 | None |

Other 429s can come from the request guard, which sets its own `Retry-After` (up to 3600), and from Cloud Run when all instances are busy. Firestore errors that look transient (codes ABORTED, UNAVAILABLE, DEADLINE_EXCEEDED, and the emulator's closed-transaction error) are retried by Search's own loop, at most 3 attempts in total within 3 seconds, with a random backoff of up to 500 ms before the second attempt and up to 1 s before the third. The Firestore SDK doesn't retry on top of that (`maxAttempts: 1`). RESOURCE_EXHAUSTED is never retried. ABORTED and the emulator's closed-transaction error get the same 3-second window in deployed code. Only tests and the local fixture widen it, through `contentionBudgetMs`.

### Reading the logs during the dev watch

Each instance counts events and writes them at most once a minute, and only when a request finishes. After a burst followed by silence, the counts are logged with the next request, and they are lost if the instance shuts down first. A quiet period in the logs is not proof that nothing was refused. Lines carry counts only, never queries, addresses, tokens or user IDs. There are at most 2 instances, so a count is per instance.

| Log message | Level | Fields | What it means |
| --- | --- | --- | --- |
| `Search limits` | info | `profile`, `shards` | Written once when an instance starts. Check that it names the right project (`development` or `production`) and 10 shards. `closed` means the project ID wasn't recognised. |
| `Search budget refused` | warn | `reason`, `count` | Misses answered 429. `reason` is one of `network`, `networkHour`, `wideHour`, `install`, `upstream`, `upstreamDay`, `newInstall`, `unverified`, `tmdbRate` or `breaker`. |
| `Search store retried` | info | `code`, `count` | A Firestore operation was retried. `code` is the gRPC code, or `none`. |
| `Search store failed` | warn | `code`, `count` | A Firestore operation failed after its retries. This covers the cache read, the breaker read, the claim, `finish`, `fail`, the lease release, the breaker write and the queueing of unknown titles. The request doesn't always fail: a failed breaker write or lease release still ends in the 429, and a failed title queue still ends in a 200. A failed claim, breaker read or `finish` gives a 503. |
| `Search TMDB breaker` | warn | `opened` | Times this instance tripped the breaker, or found it already open for longer, after a TMDB 429. A 429 whose trip failed isn't counted. |
| `Search caller network source` | info | `source`, `entries`, `count` | How the caller's network was found: `forwarded`, `socket` or `unknown`. `entries` is the number of entries in `X-Forwarded-For`, capped at 10. `count` is how many requests had that pair. |

While watching dev for three or more days (rollout step 9), look at:

- Refusals by reason. A few `network` and `tmdbRate` refusals are expected under test load. `upstream`, `upstreamDay`, `newInstall` or `unverified` means the app-wide budget or one of its shares ran out, so compare the shard totals below with the dev limits.
- `Search store retried` and `Search store failed`. Occasional retries are normal. A steady stream of `failed` lines is a Firestore problem, not a limit, though not every one means a failed request.
- `Search TMDB breaker`. Each line is a TMDB 429 on a search miss. It should be rare. If it appears repeatedly, TMDB is throttling the project's outbound traffic, and Show Detail makes no TMDB calls while the breaker is open.
- Shard totals. In the `catalogSearchBudgets` collection, add up `hourCount` across the `upstream-shard-*` documents for the current hour. It should never exceed 600, and `dayCount` should never exceed 5,000. Ignore a shard whose `hourWindow` or `dayWindow` is older than the current hour or UTC day, because it counts as 0.
- `Search caller network source`: `forwarded` should account for nearly all counts, with the same `entries` value for real devices. If `socket` or `unknown` is common, or a few testers hit `network` refusals, check the `X-Forwarded-For` layout against `functions/client-peer.js`.

### Rollback and emergency stop

- Server: redeploy the previous commit by function name (see below). No index, rules, TTL or data changes are involved.
- Emergency stop: set `searchCatalog` to `true` in the `config/catalogKillSwitch` document. `searchCatalog` then answers 503. Each instance re-reads the document at most every 30 seconds, so allow up to that long. Clients can't read or write `config/**`, and only an operator clears the flag. The `catalogBudgetShutoff` function sets this flag, along with `showDetail`, when the budget threshold is reached. It also turns season alerts off.

### Deploying a search change

Deploy `searchCatalog` by name. It needs explicit approval, and production needs its own:

```bash
firebase deploy --only functions:searchCatalog --project bingeable-b8e5e
```

The catalog job, Search and Show Detail share the settings table and the breaker. When a release changes either, deploy `syncCatalogScheduled`, `searchCatalog` and `showDetail` together, by name.

## Show Detail limits

`showDetail` limits how many cache misses reach TMDB. A saved answer never counts. The values are in `functions/catalog-projects.js` (see Settings per project), and uncached shows are answered at any time of day.

| Limit (misses only) | Development | Production | Any other project | `reason` in the log |
| --- | --- | --- | --- | --- |
| Per network bucket, per minute | 60 | 60 | 60 | `peer` |
| Per network bucket, per hour | 300 | 300 | 300 | `peerHour` |
| Per IPv6 /48 bucket, per hour | 900 | 900 | 600 | `wideHour` |
| Per verified install bucket, per hour | 60 | 60 | 60 | `install` |
| App-wide, per second | 5 | 5 | 5 | `burst` |
| App-wide, per hour | 1,500 | 1,500 | 1,000 | `hour` |
| App-wide, per UTC day | 10,000 | 10,000 | 3,000 | `day` |
| New-install share of the hour and day totals | 50% | 50% | 25% | `newInstallHour`, `newInstallDay` |
| Unverified share of the hour and day totals | 25% | 25% | 25% | `unverifiedHour`, `unverifiedDay` |

Buckets, networks and shares work as they do in Search. Each caller counts against one share at most: a verified caller whose sign-in is under 24 hours old against the new-install share, and a caller without a verified ID against the unverified share. Established callers can use whatever the other two leave.

A refused miss is answered from a recent saved copy when there is one. Otherwise the answer is `429` with `Retry-After`. A refused miss isn't counted against any of these limits. Each refused miss logs `Show detail miss refused` with `kind` and `reason`. When several limits refuse the same miss, `reason` is the one that clears last. `breaker` means the shared TMDB breaker is open.

### Recommendations

`{"kind": "recommendations", "showID": 95480, "language": "en-US"}` returns up to 20 shows that TMDB recommends for a show, as `{schemaVersion, publishedAt, stale, cards}`. The cards have the same format as Search's. Shows in our catalog come first, with the same caption as in Search; the others have none, and asking for them doesn't queue them for the catalog.

- **Saved copy.** One per show and language in `catalogDetailCache`, fresh for 7 days and deleted after 14. An empty answer is fresh for 1 day and deleted after 8. Captions aren't saved with it: they are read again for every answer that isn't in the instance's memory.
- **Bad data.** A row from TMDB that is malformed, repeated, not marked as non-adult, or the show itself is left out. If no row is left, the request counts as failed and the saved copy stays.
- **Limits.** An uncached list counts as a miss in the table above, in the same app-wide totals as show pages. Each instance also answers at most 4 of these requests a second, saved lists included; answers from the instance's memory don't count. This cap per instance is separate from the one for show pages and seasons (20 a second), and its refusals are logged as `Catalog caller rejected` with `reason` `recommendations`.
- **Switching off.** The `showDetail` flag in `config/catalogKillSwitch` stops recommendations and show pages together.

### Counters

The counters are in `catalogDetailBudgets`, server-only:

- `peer-<3hex>`: the network bucket. `window` and `count` are the minute; `hourWindow` and `hourCount` are the hour.
- `wide-<3hex>`: the /48 bucket's hour, for IPv6 callers only. It adds one read and one write to an uncached lookup.
- `install-<3hex>`: the install bucket's hour.
- `second`, `hour` and `day`: every miss.
- `hour-new`, `day-new`, `hour-unverified` and `day-unverified`: each share's part of the hour and day.
- `breaker`: the shared TMDB breaker, described under Search limits.

## Account deletion

`deleteAccount` deletes the account that calls it. The app sends `POST` with the account's ID token in the `Authorization` header and the body `{"confirm":"delete-account"}`. The account comes only from the token, so the request can't name another one. Only email and password accounts can call it. It doesn't depend on `CALLER_CHECK_MODE`, the catalog kill switch or any password reset setting.

The steps run in this order, and each one is safe to repeat:

1. Write the marker `deletions/{uid}`, which holds `deletedAt` and `expiresAt`.
2. Delete the account's phones in `alertDevices`, so none of them gets another season alert, and its counters in `alertLimits`.
3. Delete the account's `usernames` documents, which frees the name at once.
4. Delete `users/{uid}/library` and `users/{uid}/profile`.
5. Delete the password reset records tied to the account, then its email confirmation records and its document in `accountChanges`.
6. Repeat steps 2 and 3 for anything written since, then delete `users/{uid}` and everything left under it.
7. Delete the Auth user.

If a step fails, the answer is `500 {"error":"incomplete"}`. Send the request again and it starts from step 1. The Auth user goes last, so the same person can still sign in to do that. If the account no longer exists, the deletion had finished and only its answer was lost. `503 {"error":"unavailable"}` means this request deleted nothing, though an earlier one may have.

Until `expiresAt`, the rules refuse to create or change anything under `users/{uid}` or to claim a username for that account, so a device that is still signed in can't write data back. Reads, and deletes of shows or the photo document, are still allowed. A marker without `expiresAt` never expires. Password reset, email confirmation and season alerts use the same test (`functions/deletion-marker.js`). Clients can't read or write markers, and a TTL policy on `expiresAt` removes old ones.

### Deploying it

Each deploy needs approval, development first, and production needs its own. Deploy the rules and indexes before the function, because the function relies on the rules to block late writes. A rules deploy ships the whole file, so if the username rules aren't live in the project yet, follow the rollout order under Unique usernames first.

```bash
firebase deploy --only firestore:rules,firestore:indexes --project <project-id>
firebase deploy --only functions:deleteAccount --project <project-id>
```

If password reset is deployed in the project, deploy its four functions again too, so that they read the marker the same way. The same goes for `sendEmailConfirmation` and `confirmEmail`. The app version that offers account deletion comes last.

### Logs

`Account deletion finished` gives the number of usernames, reset records and email confirmation records removed. `Account deletion step failed` is an error with the step and an error code. The step `verify` means the token couldn't be checked, so this request deleted nothing. `Account deletion outcomes` gives counts by outcome, at most once a minute per instance. None of them contain addresses, usernames or account IDs.

## Password reset

The app resets a password with an 8-digit code sent by email. `requestPasswordReset` queues an email job, `sendPasswordResetCode` sends the code, `verifyPasswordResetCode` exchanges it for a ticket, and `completePasswordReset` sets the new password and signs the account's sessions out.

Only one thing at a time may change an account's password or address. While a change of address is under way, `completePasswordReset` answers `429` with a wait, and the ticket still works afterwards (see The lock under Confirming and changing an email). A finished reset also closes the account's open codes for confirming or changing its email.

A finished reset also confirms the address and ends pending changes. The code arrived at the account's address, so the account is marked as having a confirmed email. A change of address that was asked for earlier and not confirmed yet stops working. If the address changed while the reset was finishing, it is set back to the one that received the code. This takes at least a second.

If one of those last steps fails, the app is still told that the password changed, and `completePasswordReset` queues a follow-up in `passwordResetJobs`. It queues one too when Firebase didn't answer in time and the password may have changed; the app then gets a 503 and tries to sign in with the new password, so a new code is needed only if the password didn't change. `sendPasswordResetCode` picks the follow-up up. It only ends the pending changes again: it never repeats the sign-out, and it sends no email. It is tried for up to 20 hours. The job holds the account ID and a keyed hash of the address. It is deleted when it's done or when the account is deleted, and kept for about two days after the reset when someone has to look at the account (see Logs).

`completePasswordReset` has 45 seconds, and the other two endpoints have 20. The app has to wait longer than that for an answer.

The emails go out through [Resend](https://resend.com/docs/api-reference/emails/send-email). `functions/reset-mail.js` writes them and `functions/resend-transport.js` sends them. While the key, the From address, the hash key or the switch below is missing, the three endpoints answer 503 and the app offers Firebase's emailed link instead. The other functions aren't affected.

### Settings

| Key | Where | Purpose |
| --- | --- | --- |
| `PASSWORD_RESET_HASH_KEY` | Secret Manager | Random value of at least 32 bytes, different in each project. Changing it ends the resets in progress and restarts the limits. |
| `RESEND_API_KEY` | Secret Manager | A Resend key with sending access only, limited to the sending domain. Use a different one in each project. |
| `PASSWORD_RESET_FROM` | `functions/.env.<project-id>` | The From address, as a plain address without a display name. Its domain must be verified in Resend. Required. |
| `PASSWORD_RESET_RECIPIENTS` | `functions/.env.<project-id>` | Comma-separated addresses that may receive email. Empty means nobody. `*` means everyone and works only in `bingeable-prod`. |
| `PASSWORD_RESET_DAILY_SENDS` | `functions/.env.<project-id>` | Emails in any 24 hours, 30 if it isn't set. See below. Every project except `bingeable-prod` sends at most 5, whatever is set. |

Reset requests are rate limited. Past a limit, `requestPasswordReset` answers 429 or 503 until older requests expire.

Resend's free plan allows 100 emails a day, counted from midnight UTC, and 3,000 a month (checked on 2026-12-23). The quota belongs to the Resend account, so all projects share it. Code emails and "password changed" emails both count, there and towards `PASSWORD_RESET_DAILY_SENDS`. A finished reset also counts towards the limit on new requests, because it sends a second email. "Password changed" emails are never held back, so keep the projects' limits together well below 100.

What a person sees when the emails run out:

- New requests stop a little before the daily limit. From then on the app says that codes can't be sent and offers the link. Someone who already has a code can still finish, but "Send again" counts as a new request.
- If Resend refuses the email, or many resets finish just before it is sent, the request has already been accepted. The app says a code is on its way, but none arrives.

The code reads these from the environment instead of declaring them as Firebase parameters, so the other functions still deploy where they aren't set. The CLI doesn't prompt for them or report a missing `.env` value.

### The switch

The Firestore document `config/passwordReset` turns the feature on with the boolean field `enabled: true`. A missing document or any other value means off: the endpoints answer 503, and queued emails are dropped. Follow-ups of finished resets still run. A change applies to the next request.

### Turning it on

Each deploy needs approval, development first, and production needs its own.

1. Set up Resend:
   - Add the sending domain. Use a subdomain, such as `mail.example.com`, so that its reputation is separate from the main domain's.
   - Add the DNS records that Resend shows for it, exactly as shown, and wait until Resend lists the domain as verified. This can take up to 72 hours. Add a [DMARC record](https://resend.com/docs/dashboard/domains/dmarc) too.
   - Leave open and click tracking off in the domain's configuration. Both are off by default.
   - Create one key per project, with "Sending access" and only this domain.

   Resend keeps sent emails, including their text, for 30 days.
2. Deploy the indexes: `firebase deploy --only firestore:indexes --project <project-id>`. This adds the TTL policies on `purgeAt` for `passwordResetChallenges`, `passwordResetJobs` and `passwordResetLimits`, and leaves the jobs' `email` and the limits' `at` out of the indexes. The rules don't change, because no rule matches these collections.
3. Set both secrets before deploying, each with `firebase functions:secrets:set <NAME> --project <project-id>`: `PASSWORD_RESET_HASH_KEY` and `RESEND_API_KEY`. `openssl rand -base64 48` prints a suitable hash key.
4. Add the other settings above to `functions/.env.<project-id>`.
5. Deploy the four functions by name, from an interactive terminal:

   ```bash
   firebase deploy --only functions:requestPasswordReset,functions:verifyPasswordResetCode,functions:completePasswordReset,functions:sendPasswordResetCode --project <project-id>
   ```

   The first deploy of `sendPasswordResetCode` asks you to confirm that failed events are retried. Answer it there. Don't use `--force` to skip the question, because it also skips the confirmation before functions are deleted.

6. Create `config/passwordReset` with `enabled` set to `true`.
7. Ask for a code in the app with an address from `PASSWORD_RESET_RECIPIENTS` that has an account, and finish the reset. Check that both emails arrive and aren't marked as spam.

To turn it off, set `enabled` to `false`. No deploy is needed. A new secret or `.env` value takes effect only after the four functions are deployed again. To replace the Resend key, create the new one, set it, deploy, and only then delete the old one in Resend.

`sendPasswordResetCode` is a Firestore trigger, so every functions deploy also looks up the database's location, and the deploying account needs permission to read it.

### Logs

`Password reset outcomes` gives counts by outcome, at most once a minute per instance. `Password reset step failed` names the step and an error code. `Password reset emails reached the daily limit` means the sending cap was reached. `Password reset is misconfigured` names the settings to check: `RESEND_API_KEY`, `PASSWORD_RESET_FROM`, or the hash key and daily send limit. It is logged once per instance, and the endpoints answer 503 until it is fixed. None of them contain addresses, codes or account IDs.

These come from the last steps of a reset:

| Log | Meaning |
| --- | --- |
| Step `revoke`, `cancel` or `read` | Signing out the other sessions, ending pending changes of address or reading the account again failed. A follow-up is queued, unless repeating the steps worked. |
| Step `complete` | The request failed. When Firebase refused to set the password for a reason of its own, nothing changed, the app gets a `429` and the ticket works again. |
| Step `release` | The lock on the account couldn't be given back. It ends by itself within two minutes. |
| Step `address` | The address had changed and couldn't be set back. A follow-up is queued. |
| Step `follow_up` | A follow-up couldn't be queued, or failed and will be tried again. With `app/not-configured`, it waits for the settings to be put right and the functions deployed. For a disabled account a failure is logged once and not tried again. |
| `Password reset account has a different address than the one confirmed` | An error. Look at the account and check with its owner. When `completePasswordReset` logs it, the job is marked `other_address` only once the follow-up finishes, which can be more than an hour later. |
| `Password reset follow-up ended without finishing` | An error. The follow-up didn't work for 20 hours, and its job is marked `unfinished`. Check that the account still has the right address. |

To find the account behind the last two, look in `passwordResetJobs` for documents whose `review` is `other_address` or `unfinished`. Their `uid` is the account's ID in the Firebase console.

After a password change that got no answer, the follow-up runs again until an hour has passed, in case the change still arrives. That is about a dozen runs. Each one but the last ends with the error `Password reset email job will be tried again`, which is expected.

With the step `send` (a code) or `notice` (a "password changed" email), the error code says what went wrong at Resend:

| Code | Meaning | What to do |
| --- | --- | --- |
| `mail/key-refused` | The key is wrong, deleted, suspended or not allowed to send | Check the key and its domain in Resend, or set a new one and deploy the four functions |
| `mail/sender-refused` | The domain of `PASSWORD_RESET_FROM` isn't verified or isn't one the key may use | Check the domain and the key in Resend |
| `mail/daily-quota`, `mail/monthly-quota` | Resend's quota is used up | Wait for midnight UTC or the next month, lower `PASSWORD_RESET_DAILY_SENDS`, or upgrade |
| `mail/rate-limited`, `mail/provider-error`, `mail/timeout`, `mail/connection` | Resend was busy, failing or unreachable | Check [Resend's status](https://resend-status.com) if it continues |
| `mail/in-progress` | The second attempt found the first still being handled | Nothing: the email was probably sent |
| `mail/refused` | Resend refused the email for another reason | Look at the request in Resend's logs |

When Resend is busy, failing or unreachable, the email is tried once more after a second, with the same idempotency key, so that Resend doesn't send it twice. A "password changed" email has three seconds in all, so it often gets one attempt only. No other failure is tried again. After a failed code email the person can tap "Send again", which sends a new code.

If the key, the sender or a quota is the problem, no code can be sent until it is fixed, but the app still says that codes are on their way. Set `enabled` to `false` until then, so that the app offers the link.

## Confirming and changing an email

An account confirms its address, or changes it, with an 8-digit code sent by email. `sendEmailConfirmation` sends the code and `confirmEmail` checks it. Both need an App Check token and the ID token of an email and password account. A code lasts 10 minutes and allows five tries, and only the account's newest code works.

| Request to `sendEmailConfirmation` | What it does |
| --- | --- |
| `{"purpose":"confirm"}` | Sends a code to the account's own address. |
| `{"purpose":"change","email":"…"}` | Sends a code to the new address. The person must have signed in within the last 5 minutes. |
| `{"challengeId":"…"}`, with `email` for a change | Sends a new code for the same request, a minute after the last one at the earliest. The new address is needed again because only a hash of it is stored. |

A new address is always used in lower case and with its domain in ASCII. After a change, the address that is stored is exactly the one that got the code. The answer is `202` with `challengeId`, `expiresIn` and `resendIn` in seconds, or `200 {"status":"already_confirmed"}`. `confirmEmail` takes `{challengeId, code}`, with `email` for a change, and answers `200` with the `status` `confirmed` or `changed` and the account's `email`.

| Answer | Meaning |
| --- | --- |
| `400 invalid_request`, `405`, `415` | The request doesn't have the shape above. |
| `400 invalid_email` | The address is malformed, or it's the one the account has already. |
| `401 unauthorized` | A token is missing or no longer valid, or the account doesn't exist. After a finished change this is what the old session gets. |
| `403 not_allowed`, `403 sign_in_again` | Not an email and password account, or the sign-in is too old to ask for a change. |
| `409 email_in_use` | Another account has the new address. Only a right code gets this answer, and the code is used up. |
| `410 expired`, `410 start_again` | The code is over, or it can't be used any more: it was used already, a newer one was sent, or the account changed. Ask for a new one, after the check described below. |
| `422 wrong_code` | With `attemptsLeft`. |
| `422 undeliverable_domain` | With `reason`: `missing` when the domain doesn't exist, `no_mail` when it takes no email. |
| `429 rate_limited` | `retryAfter` says how many seconds to wait, an hour at most. When the wait is longer there is also `tryAgain`: `tomorrow` for up to a day, `later` for more. A code that is still valid works afterwards. |
| `429 too_many_tries` | The code is over. Ask for a new one. |
| `503 daily_limit` | The day's emails are used up. Try again tomorrow. |
| `503 send_failed` | We couldn't confirm that the code email was sent. When this was a code sent again, the earlier code has already stopped working. |
| `503 unavailable` | Something else failed, or the feature is off. |

When a change stops after the account's sessions were ended, a `409` or `503` also has `signInWith`, and the code is used up. `old` means that the address wasn't changed. `either` means that Firebase didn't say whether it was, so the new address may work or the old one.

A `503 unavailable` of `confirmEmail` without `signInWith` leaves the session as it is, but doesn't say whether the code is used up. The same code can be tried again: a `410 start_again` then means that it is. For the account's own address, reload the account first, because Firebase may have confirmed it after all.

An answer can also get lost on the way:

- After `confirmEmail` for the account's own address, repeating the request answers `410 start_again` although it worked. Reload the account first. If its email is confirmed, it's done; if not, ask for a new code.
- After `confirmEmail` for a change, no answer at all means the same as `either`. Repeating the request answers `401` or `410` if the change went through. Sign in with the new address, and if that doesn't work, with the old one.

`sendEmailConfirmation` has 45 seconds and `confirmEmail` has 60. The app has to wait longer than that for an answer.

Before a code is sent, the server asks DNS whether the domain exists and takes email. It refuses only on a clear answer: when the lookup is slow or fails, the code is sent.

### What a change does

After a right code, `confirmEmail` ends the account's sessions and its other pending changes of address, writes the new address as confirmed in one call, and tells the old address about it if that one was confirmed. When Firebase doesn't say whether the address was changed, the old one gets an email that says so. The person has to sign in again with the new address. If the sessions or the pending changes can't be ended, the address stays as it is.

Confirming the account's own address signs nobody out.

### The lock

`accountChanges/{uid}` keeps a password reset and a change of address of the same account apart. It is taken in the transaction that uses up the ticket or the code, and lasts two minutes at most. Whoever finds it taken gets `429 rate_limited`, and the ticket or code still works afterwards. It is given back once it's known what happened to the account. Passwords and addresses are written with one request that ends after 8 seconds and is never sent again (`functions/account-writer.js`).

### After a reset by link

App versions that can confirm an email call `endEmailChanges` with `POST {}` after a password sign-in on the device that asked for the link, and repeat the call until it answers `200 {"status":"ended"}`. They do so for every such sign-in up to and including the first one a day or more after the link was asked for, because the link can be used later than the next sign-in. After 30 days without one they stop. This ends the pending changes of the account's address. It needs an App Check token and the ID token of an email and password account. It sends no email, needs no settings and works whatever the switch says.

### Settings

| Key | Where | Purpose |
| --- | --- | --- |
| `EMAIL_CONFIRMATION_HASH_KEY` | Secret Manager | Random value of at least 32 bytes, different in each project and different from `PASSWORD_RESET_HASH_KEY`. Changing it ends the open codes and restarts the limits. |
| `RESEND_API_KEY` | Secret Manager | The same key as for the password reset. |
| `EMAIL_CONFIRMATION_FROM` | `functions/.env.<project-id>` | The From address, as a plain address without a display name. Its domain must be verified in Resend. Required. |
| `EMAIL_CONFIRMATION_RECIPIENTS` | `functions/.env.<project-id>` | Comma-separated addresses that may receive email. Empty means nobody. `*` means everyone and works only in `bingeable-prod`. |
| `EMAIL_CONFIRMATION_DAILY_SENDS` | `functions/.env.<project-id>` | Emails in any 24 hours, 35 if it isn't set. Every project except `bingeable-prod` sends at most 5, whatever is set. |
| `EMAIL_CONFIRMATION_SUPPORT_ADDRESS` | `functions/.env.<project-id>` | Where to write if a change wasn't yours. The emails to the old address leave it out when it isn't set. |

Requests are rate limited. Every code email counts. One that Resend refused because of the key, the sender, a quota or its own rate limit isn't held against the account or the address. A change from a confirmed address counts two emails before its code is sent, so the one to the old address can always go out.

With the default limits, all projects together stay under Resend's 100 a day. Neither feature can use the other's share. Nothing else should send from the same Resend account.

### The switch

The Firestore document `config/emailConfirmation` turns both endpoints on with the boolean field `enabled: true`. A missing document or any other value means off: they answer 503. A change applies to the next request.

### Turning it on

Each deploy needs approval, development first, and production needs its own. Set up Resend first, as described under Password reset.

1. Deploy the indexes: `firebase deploy --only firestore:indexes --project <project-id>`. This adds the TTL policies on `purgeAt` for `emailConfirmations` and `emailConfirmationLimits`, and on `expiresAt` for `accountChanges`. The rules don't change, because no rule matches these collections.
2. Set `EMAIL_CONFIRMATION_HASH_KEY` with `firebase functions:secrets:set EMAIL_CONFIRMATION_HASH_KEY --project <project-id>`, and `RESEND_API_KEY` if it isn't set yet.
3. Add the other settings to `functions/.env.<project-id>`.
4. Deploy `deleteAccount` first, so that the new records are deleted with an account:

   ```bash
   firebase deploy --only functions:deleteAccount --project <project-id>
   ```

5. Deploy the reset's functions with the new ones, so that they use the lock:

   ```bash
   firebase deploy --only functions:requestPasswordReset,functions:verifyPasswordResetCode,functions:completePasswordReset,functions:sendPasswordResetCode,functions:sendEmailConfirmation,functions:confirmEmail,functions:endEmailChanges --project <project-id>
   ```

6. Create `config/emailConfirmation` with `enabled` set to `true`.
7. Confirm and then change the address of a test account from `EMAIL_CONFIRMATION_RECIPIENTS`, and check that the emails arrive and aren't marked as spam.

To turn it off, set `enabled` to `false`. A new secret or `.env` value takes effect only after `sendEmailConfirmation` and `confirmEmail` are deployed again.

### What is stored

Every document is server-only, and none holds an address in plain text.

- `emailConfirmations`: one document for each request, with the account's ID, keyed hashes of the code and the addresses, and times. It goes a day after the last code, or with the account.
- `emailConfirmationLimits`: the times of recent emails and tries, under keyed hashes. The one for an address that got a code stays for 30 days, also after the account is deleted.
- `accountChanges`: the lock. It holds a random value and the time it ends.

TTL can take another day or so.

### Logs

`Email confirmation outcomes` and `Pending email changes outcomes` give counts by outcome, at most once a minute per instance. None of the lines contain addresses, codes, links or account IDs.

| Log | Meaning |
| --- | --- |
| `Email confirmation emails reached the daily limit` | An error. The day's emails are used up, and no more codes are sent until older ones are 24 hours old. |
| `Email confirmation emails reached the hourly limit` | A warning. Codes are sent again within the hour. |
| `Email confirmation is misconfigured` | Names the setting to check. Without a usable hash key, `RESEND_API_KEY` or `EMAIL_CONFIRMATION_FROM` both endpoints answer 503. Without a usable `EMAIL_CONFIRMATION_SUPPORT_ADDRESS` only the sentence in the emails is missing. In production this is logged when it isn't set, too. |
| `Email change ended without a known result` | An error. Firebase didn't answer, and the address may or may not have changed. The person can sign in with one of the two, and the old address was told if it was confirmed. |
| `Email confirmation step failed` | An error with the step and an error code. `send` and `notice` are emails, with the codes listed under Password reset. `revoke` and `cancel` are the sessions and pending changes that had to end first. `confirm`, `change` and `read` are calls to Firebase, and `release` is the lock, which then ends by itself. `give_back` is the count of a refused email, which then stays. |
| `Ending pending email changes failed` | An error of `endEmailChanges`. |

## Season alerts

Two alerts at 10 AM where the phone is: the day before a season starts, and the morning after its last episode, or on release day when it all comes out at once.

- `seasonAlerts` takes `POST` from a phone. `set` stores the phone in `alertDevices` and follows its shows in `alertShows`. It needs an ID token from a guest or an email and password account. It also needs an App Check token. `remove` deletes the phone and needs only its key.
- `runSeasonAlerts` runs every hour at three minutes past. It sends what is due through Firebase Cloud Messaging, then checks up to 200 followed shows with TMDB, and once a week drops the shows nobody follows any more. A phone is marked before its alerts are sent, so a crash can lose an alert but never repeats one.

A guest's record goes 180 days after the app was last opened, an account's after 360. TTL policies on `purgeAt` remove those records, the hashes of keys that are no longer in use (`alertUsedKeys`, a day) and the counters behind the limits (`alertLimits`, a day). TTL can take another day or so.

### The switch

Alerts are off until `config/seasonAlerts` holds `enabled: true`. It is read before every batch, so turning it off stops a run within a hundred phones. While it's off, `set` answers `503` and stores nothing, and `remove` keeps working. `blockedShows`, a list of TMDB show IDs, keeps single shows out of the alerts. The budget shutoff turns `enabled` off, and only an operator turns it on again. After a budget shutoff, first set `clearedForInterval` in `config/catalogKillSwitch` to the `costIntervalStart` from the shutoff's log line, and `clearedAtCost` to the month's cost so far, or the next budget message turns alerts off again.

### Deploying it

Each step needs approval, development first, and production needs its own.

1. `firebase deploy --only firestore:indexes --project <project-id>`. Wait until the `alertShows` index is ready. The rules don't change, because no rule matches these collections.
2. `firebase deploy --only functions:deleteAccount --project <project-id>`, before any phone can be stored.
3. `firebase deploy --only functions:catalogBudgetShutoff,functions:seasonAlerts,functions:runSeasonAlerts --project <project-id>`. The Firebase Cloud Messaging API has to be on, and iPhones need the APNs key uploaded in the Firebase console.
4. Set `enabled` to `true`.

To go back: turn `enabled` off, wait for the current run to end (30 minutes at most), delete `alertDevices` and `alertShows`, and only then deploy the earlier functions by name, `deleteAccount` last. Keep `seasonAlerts` deployed, because released apps still call it.

### Logs

Lines hold counts and fixed reasons, never an account, phone, time zone or show.

- `Season alerts completed`, `Season alerts need attention` or `Season alerts failed`: one an hour. `reasons` says what is wrong: `no_recent_success` (no good run in the 3 hours before), `due_but_unsent`, `phones_failed`, `key_refused` (Apple didn't accept our key, or Google didn't accept our own credentials), `sends_failing` (phones failed and nothing got through), `deadline`, `store_failed`, `switch_invalid` or `switch_unreadable`. A missing line means the function didn't run at all.
- `Season alert checks completed`, `need attention` or `failed`: the checks with TMDB. `checks_overdue` and `list_nearly_full` (60% of the followed-shows limit; the last 20% is for shows in our catalog) are the ones to act on.
- `Season alert list updated`: the weekly pass. `waiting` counts the shows that didn't fit, which the next pass tries again.
- `Season alerts limit reached`: a daily or hourly limit shared by many people is used up. `limit` is `new_records`, `network` (new records from one network), or `guests`, `recent` or `established` for the new shows of guests, recent sign-ins and other accounts.
- `Season alerts step failed`: a call from a phone that failed, by `step`. `remove` means a phone couldn't be deleted yet; the app tries again.

## Deploy Cloud Functions

`functions/index.js` defines fourteen functions, all in `us-central1`:

| Function | What it does |
| --- | --- |
| `syncCatalogScheduled` | The catalog job described above: every 6 hours in development and production, once a day at 12:00 UTC elsewhere. |
| `searchCatalog` | Public HTTPS endpoint behind the app's Search. |
| `showDetail` | Public HTTPS endpoint behind Show Detail and the recommendations for a show, so the app holds no TMDB key. |
| `catalogBudgetShutoff` | Listens on the Pub/Sub topic `catalog-budget-alerts` and switches off both catalog endpoints and season alerts when the month's cost reaches the budget threshold. |
| `deleteAccount` | Public HTTPS endpoint that deletes the calling account and its data, described under Account deletion. |
| `requestPasswordReset`, `verifyPasswordResetCode`, `completePasswordReset` | Public HTTPS endpoints for the app's password reset, described under Password reset. |
| `sendPasswordResetCode` | Runs when a `passwordResetJobs` document is created and emails the code, or finishes a reset whose last steps failed. |
| `sendEmailConfirmation`, `confirmEmail` | Public HTTPS endpoints that confirm or change an account's address with an emailed code, described under Confirming and changing an email. |
| `endEmailChanges` | Public HTTPS endpoint that ends an account's pending changes of address, described there too. |
| `seasonAlerts` | Public HTTPS endpoint where a phone turns its season alerts on or off, described under Season alerts. |
| `runSeasonAlerts` | Hourly job that sends season alerts and checks the followed shows with TMDB. |

Deploy only the functions an approved release includes, by name, to one named project:

```bash
firebase deploy --only functions:syncCatalogScheduled --project <project-id>
```

Don't run `firebase deploy --only functions` without names. It creates every function above in the target project, and it offers to delete any function the project runs that this code doesn't define.

### Settings for every functions deploy

The Firebase CLI resolves every setting the code declares, even when you deploy a single function. A non-interactive deploy stops when one has no value. Put the values in `functions/.env.<project-id>`, which Git ignores. Keep the values out of the repository, issues and pull requests.

| Key | Needed | Purpose |
| --- | --- | --- |
| `CALLER_CHECK_MODE` | Yes | `monitor` serves callers that fail the token checks and logs them. `enforce` refuses them. |
| `APP_CHECK_APP_ID` | Yes | The iOS app's Firebase app ID. App Check tokens from any other app are refused, and an empty value fails every App Check check. |
| `BUDGET_ID`, `BILLING_ACCOUNT_ID` | Yes | The Cloud Billing budget whose alerts can trigger the shutoff. |
| `DISCOVER_VERIFICATION_CAMPAIGN` | Yes, may be empty | Set it, even to an empty value, or non-interactive deploys can fail. Acts only in development. |
| `BUDGET_THRESHOLD_USD` | No (25) | Monthly cost at which `catalogBudgetShutoff` switches the catalog endpoints and season alerts off. Set it to 50 for production. |
| `TMDB_LANGUAGE` | No (`en-US`) | Catalog language. |
| `CATALOG_SYNC_LIMIT` | No (60) | Titles per run. It can only lower development's 60, and no other project reads it. |
| `CATALOG_GENRE_INTAKE`, `DETAIL_CHANGE_INVALIDATION`, `CATALOG_FEED_MEASURE`, `CATALOG_SHOW_EVIDENCE`, `CATALOG_CONTINUE_VISIBLE` | No (false) | Development switches. No other project reads them; production's values are in the table under Settings per project. `CATALOG_FEED_MEASURE` turns on the change-feed measurement described under Catalog job. `CATALOG_SHOW_EVIDENCE` fences captions by each show's own last refresh, also described there; it needs `syncCatalogScheduled`, `searchCatalog` and `showDetail` deployed. |

The password reset settings are listed under Password reset, and those for confirming an email under Confirming and changing an email. They aren't needed to deploy the other functions.

The TMDB key is a secret, not a dotenv setting. Set it with `firebase functions:secrets:set TMDB_API_KEY --project <project-id>`.

Before every functions deploy, `scripts/check-functions-env.sh` checks the dotenv files and prints file and key names only. It stops the deploy when:

- neither `functions/.env` nor `functions/.env.<project-id>` sets `CALLER_CHECK_MODE` to `monitor` or `enforce`;
- any `functions/.env*` file other than `.env.local` sets `CALLER_CHECK_MODE` to another value, or sets `FUNCTIONS_EMULATOR` or `FIREBASE_AUTH_EMULATOR_HOST`.

Set `CALLER_CHECK_MODE` per project in its dotenv file. Use `monitor` while a release's devices can't yet send App Check tokens, and switch to `enforce` once they can.
