# Release workflow

Agents own the release process. Review customer-facing change notes when needed, test the actual candidate, and approve publication. No local signing or packaging is needed.

1. From a clean up-to-date main checkout, run `python3 scripts/release-control.py prepare` to propose the next patch version and draft notes (use `--version X.Y.Z` for an explicit version). Review `release/notes.md` and open a preparation PR containing only `VERSION`, `release/candidate.json` and `release/notes.md`. Remove TODOs and internal details. Merge after checks. Do not replace an already pending candidate.
2. Fetch main after the preparation merge and run `python3 scripts/release-control.py start`. This validates the reviewed source, creates an immutable version tag and dispatches the Verified release candidate workflow from that tag. If main changed beyond the reviewed files, stop rather than tag unreviewed code. The workflow tests, signs, notarizes and attaches assets to a draft. If notarization is still processing, dispatch `release-candidate.yml` from the same tag with the previous `resume_run_id`. Do not rebuild a candidate merely to finish notarization.
3. Test the archive attached to the draft. The successful candidate run stores `verified-release` (all distributable assets, source SHA and checksums) for 90 days. A pending notarization run will not have this artifact.
4. From main, run `gh workflow run release-publish.yml --ref main -f candidate_run=RUN_ID -f candidate_attempt=ATTEMPT`. Approve the Production environment if configured. Publication verifies the candidate run, tag, current manifest and every byte against the draft before making the release public. It does not build or sign. Notes from main may be edited without changing the candidate manifest. Retry publication with the same candidate if distribution fails.

Configure `Production` for main only with any required reviewer. Configure the release environment with `APPLE_DEVELOPER_CERTIFICATE_P12_BASE64`, `APPLE_DEVELOPER_CERTIFICATE_PASSWORD`, `APPLE_NOTARY_APPLE_ID`, `APPLE_NOTARY_TEAM_ID`, and `APPLE_NOTARY_PASSWORD`; configure `HOMEBREW_TAP_DEPLOY_KEY` in Production with a dedicated SSH private key whose public key is registered with write access only on `sago-cream/homebrew-tap`. The workflow checks tap access before publication. Never expose signing material to PR runs. This workflow does not create Apple accounts or renew certificates. The agent should diagnose missing access before a release and report only account actions that require the owner.

If a release has been published, do not replace its assets; prepare a new version instead. Do not delete or move tags. A failed or expired candidate requires explicit recovery before preparing a replacement.

Publication updates the shared Homebrew tap using the sealed cask asset. The prior local release scripts are emergency tooling only; normal releases must use the hosted verified-candidate workflow.

For notarization, the verified candidate workflow accepts either the existing Apple ID/app-specific password or a team App Store Connect API key through release-environment secrets `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER_ID`, and `APPLE_NOTARY_PRIVATE_KEY` (the full p8). The key is written to a temporary protected file only during notarization and removed afterward.

### v0.12.0 recovery

Run 52332734864 stopped before packaging because macOS Bash rejected an empty
array. Recovery run 52335726629 signed an archive but failed the codesign
requirement check before submission. It has no notarization state to resume.
Keep the first recovery tag unchanged. Use the corrected notary controller
with the original application and packaging scripts. The signing environment requires
a tag. Create the lightweight tag `v0.12.0-recovery.2` once at the reviewed main
revision. Dispatch `release-candidate.yml` from that recovery tag with
`tag=v0.12.0`. Resume from the same recovery tag if necessary. Publish from
main at the identical revision. Never move either tag. The workflow
checks out the immutable tag for tests and packaging. The controller verifies
the pinned source and limits the difference to release tooling. All other
versions use the normal tag dispatch above.
