## Reviewing an app update

For a PR that changes an app's `latest/`, before merging:

* [ ] Read upstream's release notes for every version between the current one and the proposed one.
* [ ] Decide `canSkip`: `false` when this version runs a migration that later versions need.
* [ ] Check [Upstream Compose](https://github.com/futo-org/fhs-apps/blob/master/README.md#reviewing-upstream-compose-changes). Carry the changes into `latest/docker-compose.yml` or explain each difference in the review record.
* [ ] If the release notes say a version in between is required, split the PR: release the required version first with `canSkip: false`, and the newer one in the next PR.
* [ ] Release: once this PR is open, from a branch of this repo, tick one box below and CI releases with the guessed `appVersion` and pushes it here, or run `mise run release <app>` and push (always for a PR from a fork). After a new push, untick the box and tick it again to rebuild the release. Check the `appVersion` it picks (`34.0.4-apache` is `v34.0.4`).
* [ ] Wait for `validate` and `run-apps`. For a big jump, try it on a test device pointed at `store:pr-<n>` too.

<!-- release -->
* [ ] Release, can skip
* [ ] Release, required stop
<!-- /release -->
