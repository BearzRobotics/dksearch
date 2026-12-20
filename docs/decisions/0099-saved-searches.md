# 0099: Saved searches

Status: accepted; on the roadmap

## Decision

- The owner signed in can keep a search (its words and filters) with a button under the results; `/saved` lists and removes them. `saved-searches.txt` in the data directory holds the query part of each address, at most 200.
- This does not change 0012: nothing is recorded unless the owner presses the button, and nobody else's searches can be saved.
- The forms rely on the sign-in cookie being `SameSite=Lax`, which a post from another site does not carry, as for feedback (0064).

## Not done

No names, ordering or running them on a schedule.
