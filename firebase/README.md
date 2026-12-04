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

## Daily catalog job

The `syncCatalogScheduled` function is scheduled to run once a day at 12:00 UTC in `us-central1`. When deployed, it publishes completed evaluations to the `readiness` field on `shows/{showId}`. The summary records the series lifecycle, verified season numbers and poster label. `verifiedSeasonCount` counts the seasons the evidence proves complete. `fullSeasonCount` is null while the exact total is unknown. If an ongoing show’s evidence expires, its count of fully aired seasons stays unconfirmed until a daily run has enough requests left to recheck it.

A verified ended series keeps its full-series label without routine rechecks. A relevant source change triggers a recheck. If the worker detects a gap in TMDB’s change feed, it records the gap and scans up to eight catalog titles per run, saving its place. As it reaches titles whose evidence predates the end of the gap, it clears their readiness claims and queues them for rechecking within the usual run limits.

Run the offline tests from the repository root with Node 22:

```sh
npm --prefix functions test
```

The job test uses the bundled episode capture and an in-memory catalog. It prints the labels for Breaking Bad and Severance. This test requires neither a TMDB key nor a Firebase emulator.

The scheduled worker uses its existing trending and popular results to publish up to 24 ranked shows in `catalogPages/discover-v1`. The page contains only public show metadata and readiness summaries. Guests and signed-in accounts can `get` that one document. The catalog rules grant no collection queries or client writes.

To try the Firestore reader in a Debug build, start the local emulator as described above and set `DISCOVER_USE_FIRESTORE=1` and `FIRESTORE_USE_EMULATOR=1` in the Xcode Run scheme. Discover checks the page every six hours or on pull-to-refresh and hides expired readiness claims even on a cached page. If the page is unavailable, Discover shows the error with Retry and keeps any saved page. It makes no fallback TMDB request.

For an approved release, target only `functions:syncCatalogScheduled` in the intended Firebase project. This checkout contains the scheduled function. Other functions already deployed in a project have a separate release lifecycle. Connected runs use the `TMDB_API_KEY` secret.
