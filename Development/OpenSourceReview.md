# Open-source preparation review

Reviewed October 29, 2026 against `0a0102d` and all fetched branch, tag, and PR-head
history. **The repository must remain private until the historical privacy cleanup
is complete.** The owner authorized the history-preserving cleanup. On October 29, 2026:

- Rewrote and verified the history in an isolated mirror, then atomically updated
  all nine existing GitHub branches and four tags using explicit lease checks.
- Removed private fixture text, quoted examples, meeting labels, and private
  author/committer email variants. Preserved the development history and dates.
- Checked every rewritten commit tree against the intended transformations.
  Secret and privacy scans passed. Five affected tests passed at both the current
  tip and the sanitized historical fixture-introduction snapshot.
- Sanitized PR #16's description and synchronized all five local worktrees.
- Left signed release assets unchanged; retained a private backup and revision map
  outside the repository.
- Submitted GitHub Support ticket #4926701 for retained PR refs, cached commit
  views, unreachable objects, and prior versions of the PR #16 description.
- Verified stale branch work was merged or integrated, then removed eight remote
  branches, fourteen local branches, and four clean temporary worktrees. Only
  `main` remains; all four release tags are preserved. A private bundle preserves
  the sanitized branch tips for recovery.

**Publication is blocked on GitHub-held copies:** all 32 read-only PR-head refs
still point to their old commits, and GitHub's API still serves the original
sensitive fixture commit. GitHub Support must remove the relevant retained refs
and cached views before changing visibility. The repository remains private.

## Scope and results

- Fetched origin branches/tags and all 32 PR heads. The clone is not shallow.
- Inventoried 185 reachable commits and 738 unique file blobs (736 text and two app-icon assets).
- Ran Gitleaks 8.30.1 against all refs, with redacted output. It scanned 165 non-merge
  commits and reported no secrets. Its official downloaded binary was checksum-verified.
- Examined historical paths, text blobs for credential patterns, personal paths,
  email addresses, conversation fixtures, and meeting references. Manually reviewed
  the relevant fixtures, documentation, and flagged content.
- Reviewed 32 PR descriptions, seven issue comments, no inline review comments,
  no submitted review bodies, and the release metadata returned by GitHub.
  No Actions runs were present; wiki and Discussions were disabled.
- Scanned the fetched GitHub text with Gitleaks; no secrets were reported.
- No committed recording audio, private signing keys, or model-provider credentials
  were found. Git’s binary assets were the app icons. An old tool-state file held
  only counters; a stray historical file held a short capture-failure marker.

These checks are a bounded review, not a guarantee that every private phrase or
unknown credential format has been identified. Local ignored recordings, Keychain
items, external services, other people's clones, server-only unreachable objects,
and private files outside Git were not inspected. Those are not exposed simply
by changing this repository's visibility.

## Findings and current-file remediation

| Finding | Location | Action |
| --- | --- | --- |
| Real conversation text, a personal name, and a session identifier in regression data | `Tests/EarsCoreTests/Fixtures/StitchingFixture.swift`, introduced in `63736fc`; related examples in `TranscriptStitchingTests.swift` | Current files now use synthetic tokens and omit the session identity. Branch/tag history is sanitized; GitHub-held PR copies still need removal. |
| Conversation-derived example wording | Historical `Sources/EarsCore/TranscriptReconciler.swift` and `Docs/TranscriptionValidation.md`; PR #16 description | Removed from current source/documentation. PR description and branch/tag history are sanitized; retained PR diff copies remain. |
| Meeting titles in benchmark notes | Historical `Docs/DiarizationValidation.md` | Current development document uses generic experiment labels. Historical branch/tag versions are sanitized. |
| Personal/work email addresses and local hostname | Author/committer metadata | Replaced the owner's private email variants with their existing GitHub noreply address; attribution and dates remain. |
| Other short natural-language regression examples with uncertain provenance | `Tests/EarsCoreTests/TranscriptionConfidenceTests.swift` | Replaced with synthetic samples throughout branch/tag history as a precaution; regression tests pass. |

The synthetic stitching data preserves repeated-token identity, token counts,
sentence punctuation, timing, and speaker ranges. Its three affected regression tests pass,
including the case parameterized with and without word timings. No app behavior changed.

The ordinary bundle identifier, public GitHub username, Apple signing team identifier,
and certificate display name are identifiers, not private signing credentials.

## Cleanup procedure (steps 1–4 complete; GitHub cleanup pending)

1. Finish and review the current-file preparation. Pause merges while rewriting;
   make a private backup and a separate disposable mirror. Record all branch/tag tips
   and the published release asset checksums.
2. Build a private replacement inventory covering every version of the affected
   fixtures, quoted examples, meeting titles, session identifiers, commit messages,
   and author/committer emails. Do not commit original text or replacement maps.
   Use a targeted `git-filter-repo` transformation so unrelated history and test
   intent remain intact. Include all branches and tags, not only `main`.
3. Validate the rewritten mirror: repeat the secret and privacy scans, search all
   reachable blobs for the removal inventory, compare unaffected trees, and run
   regression tests at the current tip and affected historical milestones. Record
   old-to-new commit mappings privately. Review the resulting diff before any push.
4. After approval of the concrete rewritten result, update the intended GitHub
   branches/tags. Coordinate replacement of old clones/worktrees so a later merge
   does not restore the original history.
5. Clean the PR #16 description and inspect every affected PR's descriptions,
   diffs, comments, and attachments. GitHub PR refs and cached views require separate
   treatment; a force push alone is insufficient. Follow GitHub's support procedure
   for sensitive-data removal and verify the result while the repo remains private.
6. Recheck all remote refs and user-visible GitHub pages, then consider changing
   visibility. If GitHub-held copies cannot be removed, do not describe the existing
   repository as clean or make it public on that assumption.

History can be preserved as a sequence of changes, but rewritten commits and tags
will have new IDs and old PR diff views may be affected. See
[GitHub's sensitive-data removal procedure](https://docs.github.com/en/authentication/keeping-your-account-and-data-secure/removing-sensitive-data-from-a-repository).

## Release and licensing considerations

Existing notarized app ZIPs must not be edited. Rewriting Git does not invalidate
an existing app signature, but the app's embedded source revision will identify
an old commit. Preserve the private provenance mapping and explain it in release
notes; build future releases from cleaned source. Audit automatic source archives
and old tags as well as the current branch.

The MIT license covers Ears' own source. Checked-out dependency licenses are MIT
or Apache-family licenses; third-party models have separate terms, documented in
[attributions](../Docs/ThirdPartyNotices.md). The Sortformer conversion repository's
collection-level label differs from the v2.1 upstream license, so retain the
artifact-specific upstream attribution. This review does not relicense model
weights or constitute a complete binary-redistribution compliance audit. Before
redistributing models or broadening distribution, verify exact downloaded artifact
provenance and ensure required license/notice texts accompany distributed components.

Public source is compatible with the current Developer ID/notarization workflow.
Mac App Store distribution remains separate: it requires App Sandbox and App Review,
which the current direct-download configuration has not established.
