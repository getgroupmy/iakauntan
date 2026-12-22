#!/usr/bin/env python3
"""Tests for gethost_status.decide: how GET.host's commit statuses become a CI result.

    python3 scripts/ci/gethost_status_test.py
"""

import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import gethost_status as g  # noqa: E402

EARLY = 60
AFTER_FIRST_WORD = g.FIRST_WORD_SECONDS
AFTER_DEADLINE = g.DEADLINE_SECONDS


def st(context, state, description="", target_url=""):
    return {"context": context, "state": state, "description": description, "target_url": target_url}


VERCEL_BLOCKED = st("Vercel", "failure", "Account is blocked.")
APP = "GET.host: iakauntan"


class Decide(unittest.TestCase):
    def test_nothing_yet_waits_then_goes_silent(self):
        self.assertEqual(g.decide([], EARLY).kind, "wait")
        self.assertEqual(g.decide([], AFTER_FIRST_WORD).kind, "silent")
        # silence is the moment, not a minute before it
        self.assertEqual(g.decide([], AFTER_FIRST_WORD - 1).kind, "wait")

    def test_another_hosts_failure_is_not_ours(self):
        # The status cd2de0b actually carries: Vercel's, failed. It must not
        # read as GET.host's -- nor end the wait.
        self.assertEqual(g.decide([VERCEL_BLOCKED], EARLY).kind, "wait")
        self.assertEqual(g.decide([VERCEL_BLOCKED], AFTER_FIRST_WORD).kind, "silent")

    def test_pending_waits_until_the_deadline(self):
        s = [st(APP, "pending", "Deploying")]
        self.assertEqual(g.decide(s, EARLY).kind, "wait")
        # past the first-word limit a pending status is still worth waiting on
        self.assertEqual(g.decide(s, AFTER_FIRST_WORD).kind, "wait")
        self.assertEqual(g.decide(s, AFTER_DEADLINE - 1).kind, "wait")
        self.assertEqual(g.decide(s, AFTER_DEADLINE).kind, "slow")

    def test_success(self):
        v = g.decide([VERCEL_BLOCKED, st(APP, "success", "Live at http://iakauntan.com")], EARLY)
        self.assertEqual(v.kind, "success")
        self.assertEqual([s["context"] for s in v.statuses], [APP])

    def test_failure(self):
        v = g.decide([st(APP, "failure", "The deployment failed", "https://host.getcdn.link/#/d/x")], EARLY)
        self.assertEqual(v.kind, "failure")
        self.assertIn("host.getcdn.link/#/d/x", g.describe(v.statuses[0]))

    def test_error_is_a_cancellation(self):
        self.assertEqual(g.decide([st(APP, "error")], EARLY).kind, "cancelled")

    def test_a_preview_is_not_the_deployment(self):
        s = [st(APP + " preview", "failure")]
        self.assertEqual(g.decide(s, EARLY).kind, "wait")
        s = [st(APP + " preview", "failure"), st(APP, "success")]
        self.assertEqual(g.decide(s, EARLY).kind, "success")

    def test_two_applications_must_both_succeed(self):
        two = [st(APP, "success"), st("GET.host: iakauntan-demo", "pending")]
        self.assertEqual(g.decide(two, EARLY).kind, "wait")
        two = [st(APP, "success"), st("GET.host: iakauntan-demo", "failure")]
        self.assertEqual(g.decide(two, EARLY).kind, "failure")

    def test_failure_outranks_cancellation_and_pending(self):
        s = [st(APP, "pending"), st("GET.host: b", "error"), st("GET.host: c", "failure")]
        self.assertEqual(g.decide(s, EARLY).kind, "failure")
        s = [st(APP, "pending"), st("GET.host: b", "error")]
        self.assertEqual(g.decide(s, EARLY).kind, "cancelled")

    def test_a_pinned_context_ignores_the_others(self):
        s = [st(APP, "success"), st("GET.host: other", "failure")]
        self.assertEqual(g.decide(s, EARLY, context=APP).kind, "success")
        self.assertEqual(g.decide(s, EARLY, context="GET.host: other").kind, "failure")
        # a pinned context that never appears is silence, however busy the commit
        self.assertEqual(g.decide(s, AFTER_FIRST_WORD, context="GET.host: none").kind, "silent")

    def test_the_prefix_is_exact(self):
        # GET.host writes "GET.host: <name>"; a context that only resembles it is not GET.host's
        for c in ("GET.host:iakauntan", "get.host: iakauntan", "GET.hostx: iakauntan", "ci/GET.host: iakauntan"):
            self.assertEqual(g.decide([st(c, "failure")], EARLY).kind, "wait", c)


if __name__ == "__main__":
    unittest.main()
