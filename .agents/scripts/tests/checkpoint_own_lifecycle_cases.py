#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
"""GH#43159: a continuation's own lifecycle cannot cause snapshot_changed.

Mixed into the automatic admission runner, which supplies admission, fixture,
comment and claimed.
"""

import copy


class OwnLifecycleCases:
    def own_lifecycle_push_fence(self):
        """GH#43159: claim, own transfer and lease comments, then the push fence."""
        lease = "automatic"
        own = "session=checkpoint-42 device=test-device"
        data = self.fixture()
        data["trusted_logins"] = ["worker"]
        data["issue"].update(assignees=[])
        data["issue"]["labels"] = [{"name": "origin:interactive"}, {"name": "status:available"},
                                   {"name": "needs-ai-recovery"}]
        release = self.comment(2, "CLAIM_RELEASED reason=worker_draft_checkpoint runner=worker", "worker", "MEMBER")
        release["_release_body_unedited"] = True
        data.update(comments=[release], session="checkpoint-42", device="test-device", claiming=True)
        snapshot = self.admission.admission(copy.deepcopy(data))["snapshot"]
        claim = self.comment(4, f"DISPATCH_CLAIM nonce={lease} lease_token={lease} runner=worker {own} "
                                "phase=prelaunch expires_at=1788616800 checkpoint_mode=automatic "
                                f"checkpoint_owner=none checkpoint_status=available checkpoint_snapshot={snapshot}",
                             "worker", "MEMBER")
        prelaunch = self.comment(5, f"DISPATCH_LEASE phase=prelaunch lease_token={lease} {own} "
                                    "expires_at=1788616800", "worker", "MEMBER")
        ready = self.comment(6, f"DISPATCH_LEASE phase=ready lease_token={lease} {own} "
                                "attempt_id=runtime-one expires_at=1788616800", "worker", "MEMBER")
        for item in (claim, prelaunch, ready):
            item["_release_body_unedited"] = True
        # Own transfer: assigned, in-progress, blocked-only companion removed.
        data["issue"].update(assignees=[{"login": "worker"}])
        data["issue"]["labels"] = [{"name": "origin:interactive"}, {"name": "status:in-progress"}]
        # The worker's credential sees private membership as CONTRIBUTOR.
        for item in (release, claim, prelaunch, ready):
            item["author_association"] = "CONTRIBUTOR"
        data.update(comments=[release, claim, prelaunch, ready], lease=lease,
                    claiming=False, attempt="runtime-one")
        return data

    def test_own_lifecycle_cannot_cause_snapshot_changed(self):
        data = self.own_lifecycle_push_fence()
        self.assertEqual(self.admission.admission(copy.deepcopy(data))["claim_id"], 4)
        foreign = {"brief": lambda d: d["issue"].update(body=d["issue"]["body"] + " revised"),
                   "label": lambda d: d["issue"]["labels"].append({"name": "bug"}),
                   "history": lambda d: d["comments"][0].update(body=d["comments"][0]["body"] + " edited")}
        for case, mutate in foreign.items():
            changed = copy.deepcopy(data)
            mutate(changed)
            with self.subTest(case=case), self.assertRaises(ValueError) as refused:
                self.admission.admission(changed)
            self.assertEqual(refused.exception.reason, "snapshot_changed")

    def test_legacy_sealed_claim_still_verifies(self):
        data = self.claimed()
        prior = copy.deepcopy(data)
        prior.update(comments=[], lease="")
        legacy = self.admission.seal(self.admission.binding(prior, "worker", "in-review", [], legacy=True))
        claim = data["comments"][0]
        claim["body"] = claim["body"].rsplit("checkpoint_snapshot=", 1)[0] + "checkpoint_snapshot=" + legacy
        self.assertEqual(self.admission.admission(data)["claim_id"], 4)
