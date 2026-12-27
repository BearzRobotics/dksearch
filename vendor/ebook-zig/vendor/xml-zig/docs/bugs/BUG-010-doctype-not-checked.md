# BUG-010: Malformed DOCTYPE declarations are accepted

- **Severity:** Medium
- **Status:** Fixed in 0.2.0 (b49167f)
- **Location:** `src/reader.zig:652-689`

## Problem

After `<!DOCTYPE` the parser only balances brackets, quotes, comments and processing instructions. It does not require the space or the root name, and accepts any text after the internal subset. Checking this outer shape (production 28) needs no DTD interpretation. XML-2 says documents that are not well-formed MUST be refused. The conformance runner hides these failures (TEST-007).

## Evidence

Accepted by xml-zig and rejected by `xmllint`:

* `<!DOCTYPEa><a/>`
* `<!DOCTYPE><a/>`
* `<!DOCTYPE a [ ] junk ><a/>`

`--` inside a DTD comment is also accepted: `<!DOCTYPE a [ <!-- a -- b --> ]><a/>`.

W3C cases that are accepted and excused include `not-wf-sa-056`, `not-wf-sa-164`, `ibm-not-wf-P28-ibm28n01/02/03` and `ibm-not-wf-P75-ibm75n02`.

## Suggested fix

Parse `S Name (S ExternalID)? S? ('[' intSubset ']' S?)?`, keeping the subset opaque apart from what is needed to find its end.

## Effect of the fix on existing behaviour

Input that is accepted today would be rejected. That is what the spec requires. The DTD *contents* can stay unchecked, as documented.
