# 0115: A peer may be asked where a citation is

Status: accepted

## Context

The owner's statutes are indexed on one server and the books on another, so `MCL 566.108` was not found from the box that finds `John 3:16`.

## Decision

- `GET /api/v1/cite` answers with this node's own documents for a citation, by the rules of 0114. It does not ask further peers.
- A `[[peer]]` with `citations = true` is asked only when this node identifies no document. The default is off: nothing typed leaves the server for this unless its owner chose it.
- The peer's documents are linked on the peer, as other peer results are.
- The peer is given five times its `timeout_ms`, since finding a citation reads documents.

## Consequences

The reader's browser has to reach the peer. A limited visitor gets no answer from peers. Chat does not use this.
