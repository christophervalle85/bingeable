# Shared Search results

The Debug Search pilot lets guests and signed-in viewers search TMDB’s TV catalog, including shows outside Discover. The phone sends the title to `searchCatalog`. Results can open Detail or be saved to a shelf even when readiness is unknown. Search keeps recently opened shows on the device and uses the existing Library store for bookmarks.

## Request and response

The phone posts JSON with `query`, `language: "en-US"` and `page: 1`. The function accepts eight languages and pages 1–10, validates a 2 KiB body limit and limits the normalized query to 100 Unicode code points and 400 UTF-8 bytes. The cache key hashes the case-normalized query, language and page. Whitespace is normalized, and punctuation and accents are preserved. Search terms and account identifiers do not appear in the client request URL or cache document name.

A successful response uses Discover’s version 1 envelope and contains up to 20 unique cards in TMDB order. The phone keeps its existing single-character matching behavior. Breaking Bad can show “Full series” and Severance “2 full seasons” when the catalog verifies those facts. Missing, invalidated or expired evidence yields “Readiness unconfirmed”. A successful empty response means no matches. The pilot surfaces errors without repeating the search directly against TMDB. [iOS reader](../../bingeable/Data/Repositories/SearchCatalogRepository.swift) · [Search function](../../functions/search-catalog.js)

## Cache, costs and verification

- A nonempty match list is fresh for 15 minutes and an empty list for two. A fresh empty hit reads only the private cache document. A nonempty hit also reads one catalog control document and one show document plus one worker record per match, all in a single additional batch. With 20 matches that is 42 document reads in total. These reads pick up readiness corrections. Both kinds of cache hit make zero TMDB requests.
- On a miss, a Firestore transaction checks two budget counters and claims the lookup for ten seconds. Concurrent requests wait briefly for the owner’s result. A successful lookup writes the matches. An upstream failure sets a five-second retry delay and returns an error. Misses, polling and transaction retries can add document reads and writes.
- The pilot admits six upstream misses per minute per hashed peer bucket and 100 per hour globally. Fresh hits still incur Firestore reads. A cold result can submit up to four missing titles for verification, with a shared cap of 12 new titles per six hours. The scheduled worker verifies seasons. A queue failure still leaves the search results usable. [Search store](../../functions/search-store.js) · [Scheduled worker](../../functions/catalog-job.js)

## Run the loopback pilot

From the repository root, use Node 22 with the Functions dependencies installed. Start with an isolated Firestore emulator already listening on `127.0.0.1:45561`. The fixture creates a random `demo-search-*` project in that emulator and substitutes four local shows for TMDB. Leave it running for the simulator.

```sh
export FIRESTORE_EMULATOR_HOST=127.0.0.1:45561
npm --prefix functions test
node functions/test/search-fixture.cjs 45562
```

In a second terminal, set `SEARCH_SIMULATOR_UDID` to an isolated simulator’s UDID. The UI tests reset its test Library and recents.

```sh
TEST_RUNNER_SEARCH_CATALOG_UI_PORT=45562 xcodebuild -scheme bingeable \
  -destination "platform=iOS Simulator,id=$SEARCH_SIMULATOR_UDID" \
  -parallel-testing-enabled NO -only-testing:bingeableUITests/SearchCatalogUITests test
```

For manual use on the isolated simulator, set `SEARCH_USE_CATALOG=1`, `FUNCTIONS_USE_EMULATOR=1`, `FUNCTIONS_EMULATOR_PORT=45562` and `UI_TEST_USE_FIXTURE_REPOSITORY=1` in the Debug Run scheme. The last flag keeps Detail and Discover on fixtures. The app needs a valid Firebase Debug configuration with a project ID to construct the local Search route. Search for `Q` to see an unverified title, `zzzz` for no matches, or `fixture outage` for a service error. [Loopback fixture](../../functions/test/search-fixture.cjs) · [Simulator checks](../../bingeableUITests/SearchCatalogUITests.swift)

## Before hosted use

Turning off `SEARCH_USE_CATALOG` restores the existing reader. Release builds ignore the flag. Before a separate hosted rollout, verify how the ingress proxy groups socket peers. Clients sharing a proxy address or one of the 4,096 buckets share a miss allowance. The handler ignores forwarded client addresses. Keep the TMDB credential in the function’s bound secret and cache, budget and work documents server-only. Confirm that the Firestore TTL policy is active for `catalogSearchCache.purgeAt`. The store marks entries for cleanup after 24 hours. That deadline is separate from the 15-minute and two-minute match lifetimes. [Function configuration](../../functions/index.js) · [TTL configuration](../../firebase/firestore.indexes.json)
