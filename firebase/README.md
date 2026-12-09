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

## Deploy rules/indexes

```bash
firebase deploy --only firestore:rules,firestore:indexes
```

## Catalog job

The `syncCatalogScheduled` function in `us-central1` is scheduled every 6 hours (00:00, 06:00, 12:00 and 18:00 UTC). Only the development project (`bingeable-b8e5e`) runs at every slot. Any other project, including one whose project ID can't be resolved, runs only the 12:00 UTC slot; the other slots return before reading Firestore or calling TMDB, so production still runs once a day. This also applies to a manual **Force run** from Cloud Scheduler: in production it does work only between 12:00 and 17:59 UTC, and at other times it logs `Catalog run skipped outside the daily slot` and stops. When deployed, it publishes completed evaluations to the `readiness` field on `shows/{showId}`. The summary records the series lifecycle, verified season numbers and poster label. `verifiedSeasonCount` counts the seasons the evidence proves complete. `fullSeasonCount` is null while the exact total is unknown. If an ongoing show’s evidence expires, its count of fully aired seasons stays unconfirmed until a run has enough requests left to recheck it.

Each run refreshes up to 30 shows and makes up to 100 TMDB requests. The development project gets up to 60 shows and 200 requests; `catalogRunCaps` in `functions/catalog-projects.js` sets both, so no environment file can raise production's. A show's seasons are fetched in batches: one request covers up to 20 seasons and about 400 episodes, and a show gets at most two batches per run before the rest waits for the next run. A batch that is too large is split in half and each half retried, and a season that TMDB leaves out of a batch (or returns without a usable ID) is requested again on its own. Both are extra requests, and all of a show's season requests in one run share a limit of 25; when it runs out, the show continues in the next run. Each run also queues up to 100 older show records that have no queue entry yet, using Firestore reads only.

The run report logged after each run includes these counts, which never include show IDs or titles: `feedRequests` (change-feed pages requested), `recheckRequests` (per-show change histories), `changeSlotsUsed` (changed shows picked ahead of the due order), `seasonBatchRequests`, `seasonsFetched`, `batchSplits`, `maxBatchBytes` (largest batch response, decompressed) and `missingAppendedSeasons`. It also records `titleLimit` and `requestLimit` (the caps this run used), `durationMs` (the handler's elapsed time) and `tmdbThrottled` (true once TMDB answered 429, after which the run makes no more requests). Its `errors` list is the exception: a failed refresh is logged as `Refresh failed for show <id>`, with the TMDB show ID.

A verified ended series keeps its full-series label without routine rechecks. A relevant source change triggers a recheck. If the worker detects a gap in TMDB’s change feed, it records the gap and scans up to eight catalog titles per run, saving its place. As it reaches titles whose evidence predates the end of the gap, it clears their readiness claims and queues them for rechecking within the usual run limits.

Run the offline tests from the repository root with Node 22:

```sh
npm --prefix functions test
```

The job test uses the bundled episode capture and an in-memory catalog. It prints the labels for Breaking Bad and Severance. This test requires neither a TMDB key nor a Firebase emulator.

The catalog worker keeps up to 24 ranked shows in `catalogPages/discover-v1`. In development it also builds genre shelves from stored shows, with no additional TMDB requests. The `catalogPages/discover-v2` manifest lists the content digest of each shelf page. Changed pages replace the previous contents at the same paths. The shared build supports up to 1,000 show documents. Overflow preserves the last complete catalog. Guests and signed-in viewers can `get` the public manifest, shelf pages and `discover-v1`. Catalog queries, private records and writes remain restricted to the backend.

To try the Firestore reader in a Debug build, start the local emulator as described above and set `DISCOVER_USE_FIRESTORE=1` and `FIRESTORE_USE_EMULATOR=1` in the Xcode Run scheme. Discover checks the manifest every six hours or on pull-to-refresh. It uses `discover-v1` if the manifest is unpublished. On a refresh error it keeps saved content and offers Retry without calling TMDB. Discover hides a readiness label when its evidence expires. At 48 hours after manifest publication, all remaining labels and the “Ready to binge” shelf are hidden until a fresh manifest arrives.

## Deploy Cloud Functions

`functions/index.js` defines four functions, all in `us-central1`:

| Function | What it does |
| --- | --- |
| `syncCatalogScheduled` | The catalog job described above: every 6 hours in development, once a day at 12:00 UTC elsewhere. |
| `searchCatalog` | Public HTTPS endpoint behind the app's Search. |
| `showDetail` | Public HTTPS endpoint behind Show Detail, so the app holds no TMDB key. |
| `catalogBudgetShutoff` | Listens on the Pub/Sub topic `catalog-budget-alerts` and switches off both catalog endpoints when the month's cost reaches the budget threshold. |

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
| `DISCOVER_VERIFICATION_CAMPAIGN` | Yes, may be empty | Set it, even to an empty value, or non-interactive deploys can fail. |
| `BUDGET_THRESHOLD_USD` | No (25) | Monthly cost at which `catalogBudgetShutoff` switches the catalog endpoints off. |
| `TMDB_LANGUAGE` | No (`en-US`) | Catalog language. |
| `CATALOG_SYNC_LIMIT` | No (60) | Titles per run. It can only lower the project's cap (60 in development, 30 elsewhere), so the default leaves production at 30. |
| `CATALOG_GENRE_INTAKE`, `DETAIL_CHANGE_INVALIDATION` | No (false) | Development features. They take effect only in the development project. |

The TMDB key is a secret, not a dotenv setting. Set it with `firebase functions:secrets:set TMDB_API_KEY --project <project-id>`.

Before every functions deploy, `scripts/check-functions-env.sh` checks the dotenv files and prints file and key names only. It stops the deploy when:

- neither `functions/.env` nor `functions/.env.<project-id>` sets `CALLER_CHECK_MODE` to `monitor` or `enforce`;
- any `functions/.env*` file other than `.env.local` sets `CALLER_CHECK_MODE` to another value, or sets `FUNCTIONS_EMULATOR` or `FIREBASE_AUTH_EMULATOR_HOST`.

Real iPhones send App Check tokens only after App Attest is registered for the app, which needs an Apple Developer Program team. Until then, only Debug builds with a registered App Check debug token send them, so keep `CALLER_CHECK_MODE=monitor` wherever real devices call the endpoints.
