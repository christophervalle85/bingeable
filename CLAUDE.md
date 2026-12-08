# Bingeable

An iOS app in SwiftUI (`bingeable/`) backed by Firebase: Firestore rules in `firebase/` and Cloud Functions in `functions/`, which run on Node 22.

## Checks

Run these from the repository root.

```bash
# Cloud Functions unit tests (no emulator or TMDB key needed)
npm --prefix functions test

# Functions and Firestore rules tests against the local emulators
firebase emulators:exec --project demo-bingeable --only auth,firestore "npm --prefix functions test && node --test firebase/library-rules.test.cjs"

# iOS unit tests on the dedicated QA simulator ("Bingeable ShowDetail P2 QA")
xcodebuild -scheme bingeable -destination 'platform=iOS Simulator,id=764E78D0-D295-4BDF-9F3D-CE241398AE47' -parallel-testing-enabled NO -only-testing:bingeableTests test
```

Without the emulators, the functions suite skips the tests that need them. There is no lint script.

Keep iOS parallel testing off. With it on, `SearchViewModelTests` and `LibraryStoreSyncTests` fail in the simulator clones, but they pass when run one at a time. If xcodebuild reports the simulator as "Busy", run it again.

## Deploys

- Deploy functions by name only, for example `firebase deploy --only functions:syncCatalogScheduled --project bingeable-b8e5e`. A plain `--only functions` deploy would try to delete the legacy `syncShowOnDemand`, which still runs in development.
- Development is `bingeable-b8e5e` and production is `bingeable-prod`. Each deploy needs explicit approval, and production needs its own.
- See `firebase/README.md` for the full deploy guide.

## Git

- Commit messages use Conventional Commits (`feat(catalog): …`). Older commits use a plain-sentence style, so don't copy them.
- `docs/` holds local specs, runbooks and handoffs and is not tracked. Never stage it.
