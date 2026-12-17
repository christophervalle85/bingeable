# Product

<!-- impeccable:product-schema 1 -->

Inferred on 2026-12-16 from the local product proposal (`docs/specs/bingeable-product-direction.md`) and the app code, then used for the Show Detail redesign. The owner has not reviewed this file line by line yet; correct anything that's wrong.

## Platform

ios

## Users

Someone who has heard about a show and wants to know whether to start it, often for a weekend. They are deciding, not watching: they want to know whether they can finish a season or the whole series, and where it streams in their country. If they decide to wait, they save it and come back later.

## Product Purpose

Bingeable tells a viewer whether a show is ready to binge: whether a season is fully aired, whether the series has ended, and which services carry it in their region. Success is a correct "start it now or wait" decision in about 30 seconds, and saved shows waiting for them on the next visit.

## Positioning

Readiness is verified from episode-level data (every expected episode of a season has aired, finale confirmed) instead of trusting a status flag. Bingeable says "Season 2 fully aired" or "The whole series is out" only when the catalog confirms it, and says "unconfirmed" otherwise.

## Operating Context

- Three tabs: Discover, Search and Library. Show Detail opens from any of them.
- Library shelves: Waiting, Watching, Finished. Saving to Waiting takes one tap; Undo restores the previous shelf.
- Guests can use the app without an account; signing in syncs saves.

## Capabilities and Constraints

- Catalog data comes from TMDB through the app's own Firebase functions (`showDetail`, `searchCatalog`, catalog pages). Streaming availability is TMDB's JustWatch data and must be credited.
- Availability must match the viewer's country exactly; never substitute another country's providers.
- Ratings available today: TMDB user score (vote average out of 10 and vote count).
- Episode synopses are revealed on request to avoid spoilers.
- Out of scope for now: playback, reminders, episode progress tracking, personalized recommendations.

## Brand Commitments

- Name: Bingeable. Wording: "Save to Waiting", "Saved in {shelf}", "The whole series is out.", "Season N complete", "Ongoing", "Ended", "Canceled".
- The existing "WatchGuide" look: cream paper, serif display titles, system sans for facts and buttons, a cinematic cover image on Show Detail, accent color reserved for actions.

## Evidence on Hand

- Real catalog data from TMDB in the dev project. No testimonials, press or user research yet; don't invent any.

## Product Principles

1. Say only what's verified; label the rest as unconfirmed.
2. Answer "can I finish it, and where can I watch it" before anything else.
3. Saving is one tap and always undoable.
4. Calm over busy: no attention-seeking motion, no loading screens where data can be waited for briefly.

## Accessibility & Inclusion

Support Dynamic Type up to the largest sizes (metadata stacks, actions wrap), VoiceOver, Reduce Motion, Reduce Transparency, both appearances, and 44 × 44 pt targets.
