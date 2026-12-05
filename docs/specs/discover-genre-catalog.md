# Browse the development catalog

People should be able to keep scrolling through a genre and find shows already stored in Firestore, including titles outside the Trending and Popular selections.

## Publication

The daily development worker builds shelves from shows already in Firestore. Featured takes up to two titles from TMDB’s Trending This Week and Popular lists. Ready to binge requires a verified first season. Genre shelves use stored tags and can include shows with unconfirmed readiness. Comedy and Drama come first, followed by other genres in descending order of shelf size. More to explore contains shows without a named genre.

Under the worker lease, one shared build can cover up to 1,000 show documents. It checks for a 1,001st document and reads private work records for shows with readiness summaries. Exceeding the show or publication limits reports overflow and leaves the previous catalog intact. [Worker store](../../functions/catalog-store.js)

The `catalogPages/discover-v2` manifest holds the featured cards and a list of page digests for each shelf. Each `catalogPages/browse-v2-{row}-{index}` document holds up to 24 public cards. A single transaction replaces changed pages at the same paths, deletes obsolete pages and updates the manifest. Guests and signed-in viewers can `get` these documents and the original `catalogPages/discover-v1`. Clients cannot list the catalog, read private inputs or write pages. [Publisher](../../functions/discover-browse.js) · [Rules](../../firebase/firestore.rules)

## App

Discover checks the manifest every six hours or on pull-to-refresh. An unpublished manifest selects the original Firestore page. As viewers scroll, the phone loads more pages in the same shelf, checking their digests and rejecting duplicate titles. Viewers can retry a failed page. Bookmark and Detail actions stay available.

Across shelves, verified cards show “Full series”, “1 full season”, “N full seasons” or “No full seasons yet”. Unconfirmed cards have no readiness label. The phone honors each verdict’s expiry and removes ineligible cards from Ready to binge. At 48 hours after manifest publication, it hides all readiness labels and the Ready to binge shelf until a fresh manifest arrives. Other posters remain browsable. [Reader](../../bingeable/Features/Discover/DiscoverBrowseViewModel.swift) · [Card labels](../../bingeable/Data/Repositories/DiscoverCatalogPage.swift)

## Rollout and acceptance

- Seed from development Firestore without TMDB traffic. Keep the daily worker's existing cadence, request budget and verification policy. Update the browsing catalog after scheduled changes.
- Test three consecutive pages, an off-shortlist verified show, unverified and expired evidence, malformed pages, retries and cached reads. Test guest and authenticated access and private-data denial on the emulator.
- Check live unique titles, shelf sizes and the source of ready labels. Build the development app and verify scroll, bookmarks and labels on an isolated simulator. Update the owner's Device Hub in place and leave Discover open.
- Roll back to the existing Discover reader and worker if needed. Production and new upstream discovery requests are outside this rollout.
