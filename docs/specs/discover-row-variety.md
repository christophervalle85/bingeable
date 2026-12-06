# Discover row variety

Status: approved for build, December 5, 2026. Development Browse only.

## Problem

Browse puts every show in Ready to binge and in each of its genre rows, and every row uses the same order (poster first, then vote count, vote average, name, ID). Popular multi-genre shows therefore open several rows at once.

On the development catalog on December 5, the 2 Featured cards plus the first 8 cards of each of the 18 rows made 118 slots, but only 86 different shows. Rick and Morty and INVINCIBLE each opened 4 rows. Stranger Things, House of the Dragon and Black Mirror each opened 3. The big genre rows hold 144 to 475 shows, so there are enough alternatives to avoid the repetition.

## User story

As someone browsing Discover, I see a different show at the front of each row, so that scrolling down the page shows me as many options as possible.

## Behavior

- Each row has a *front*: its first 8 cards (`ROW_FRONT_SIZE`). That's about two or three swipes on a phone.
- A show may appear in only one front, and never in a front if it is a Featured card.
- Fronts are assigned from the smallest row to the largest, because small rows have the fewest alternatives. Rows with the same size keep display order. Each row's front is its first `ROW_FRONT_SIZE` members, in the existing popularity order, that no earlier front or Featured card has claimed.
- After the front, the row continues with all its remaining members in the existing popularity order. That includes shows claimed elsewhere.
- If a row doesn't have enough unclaimed members, its front is shorter and the claimed shows follow in popularity order. A row never loses a member.
- Unchanged:
  - row membership, counts, row display order and page size;
  - page and manifest formats, Featured selection, and every size limit;
  - the app's reader, cache and rules.
- The order depends only on the published data, so publishing the same input twice gives the same pages.
- Claims chain from small rows to large ones. A ranking change in a small row can therefore change the front of larger rows and rewrite their first pages. Ordering changes past the front still rewrite pages, as they do today. The worst-case writes per publish are unchanged, because every page can already be rewritten.
- Ready to binge takes part in claiming like any other row. The app hides Ready when its lease lapses and drops Ready cards whose proof has expired. Until the next publish, those shows lead no row. This is acceptable because Ready is usually what people see first, and a lapse is rare and fixed by the next daily publish.

## Out of scope

- Rotating fronts daily. This is a possible later step: it would rewrite about 80 pages per run.
- Personalised ordering, or removing shows from genre rows.
- Changing how the app orders a row's cards on the client. The app keeps the server order.

## Acceptance criteria

1. No show appears in two fronts, or in a front and in Featured, when unclaimed members are available.
2. Each row's members are the same set as before, and `count` is unchanged.
3. A row's front is its highest-ranked unclaimed members, in popularity order. Its other members follow in popularity order.
4. When a row has fewer unclaimed members than `ROW_FRONT_SIZE`, it still lists every member, with claimed ones after its front.
5. Building the catalog is deterministic and doesn't depend on the input order of shows.
6. How digests are computed, the size limits and the publisher's transaction behavior are unchanged. The first publish changes the digests of reordered pages.
7. On live development data, the 118 front slots measured above become at least 110 different shows. Before deploy, running the new ordering on the published December 5 pages gave 118. Confirming it after deploy is pending.

## Security and privacy

None. This only reorders public card data that is already published, and no new fields or reads are added.

## Observability

No new logs. To measure repetition, read the public `catalogPages/discover-v2` manifest and page 0 of each row (`browse-v2-<row>-0`). Then count the different show IDs among the Featured cards and each row's first `ROW_FRONT_SIZE` cards, and compare that with the number of slots.

## Testing

Unit tests in `functions/test/discover-browse.test.js`:
- overlapping genres produce disjoint fronts;
- Featured cards are kept out of fronts;
- members and counts are preserved;
- a small row falls back to claimed shows without losing members;
- the result is the same for shuffled input;
- a small Ready row claims before larger genre rows without changing display order.

Run the full functions suite with and without the Firestore emulator.

## Rollout

Ships with the next development deploy of `syncCatalogScheduled`, which needs separate approval. The first publish after deploy rewrites the reordered pages, well within the 450-write limit (81 pages on December 5).

Rollback: redeploy the previous function. The next publish restores the old order.
