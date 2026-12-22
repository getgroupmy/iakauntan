#!/usr/bin/env python3
"""Tests for scripts/ci/nginx_conf.py.

    python3 scripts/ci/nginx_conf_test.py

The generator is only worth having while it refuses a routing file it was
not written for: GET.host would otherwise serve a route Vercel has and
nginx silently lacks. So most of what is asserted here is refusals, each
of a real way the JSON can drift, and each on a copy of the real file.
"""

from __future__ import annotations

import copy
import json
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nginx_conf  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
CONFIG = os.path.join(ROOT, "deploy", "vercel-output-config.json")


def real() -> dict:
    with open(CONFIG) as f:
        return json.load(f)


class TheRealFile(unittest.TestCase):
    def test_it_renders(self):
        text = nginx_conf.render(real())
        self.assertIn("listen 80 default_server;", text)

    def test_every_security_header_reaches_every_location(self):
        # nginx drops a level's add_header lines once a location has its
        # own, so the CSP has to be written into every location -- count
        # the locations and the CSP lines and they must agree.
        text = nginx_conf.render(real())
        csp = real()["routes"][0]["headers"]["Content-Security-Policy"]
        locations = text.count("location ")
        self.assertEqual(text.count(f'add_header Content-Security-Policy "{csp}" always;'), locations)
        for name in nginx_conf.SECURITY:
            self.assertEqual(text.count(f"add_header {name} "), locations, name)

    def test_the_tesseract_wasm_is_typed_and_kept_a_year(self):
        text = nginx_conf.render(real())
        block = text[text.index("location ^~ /tesseract/"):text.index("# Route 3")]
        self.assertIn('default_type "application/wasm";', block)
        self.assertIn('add_header Cache-Control "public, max-age=31536000, immutable" always;', block)
        self.assertNotIn("must-revalidate", block)

    def test_the_app_links_are_json_for_an_hour(self):
        text = nginx_conf.render(real())
        for name in nginx_conf.WELL_KNOWN:
            block = text[text.index(f"location = /.well-known/{name}"):]
            block = block[:block.index("try_files")]
            self.assertIn('default_type "application/json";', block, name)
            self.assertIn('add_header Cache-Control "public, max-age=3600" always;', block, name)

    def test_a_missing_file_is_a_404_by_the_extensions_in_the_json(self):
        text = nginx_conf.render(real())
        exts = nginx_conf.missing_extensions(real()["routes"][7]["src"])
        self.assertIn("traineddata", exts)
        self.assertIn(f'if ($uri ~* "\\.({"|".join(exts)})$")', text)
        self.assertIn("return 404;", text)
        self.assertIn("rewrite ^ /index.html last;", text)

    def test_a_header_value_can_change_freely(self):
        c = real()
        c["routes"][0]["headers"]["X-Frame-Options"] = "SAMEORIGIN"
        self.assertIn('add_header X-Frame-Options "SAMEORIGIN" always;', nginx_conf.render(c))


class WhatItRefuses(unittest.TestCase):
    def refused(self, c: dict, words: str):
        with self.assertRaises(nginx_conf.RouteError) as e:
            nginx_conf.render(c)
        self.assertIn(words, str(e.exception))

    def test_a_route_added(self):
        c = real()
        c["routes"].insert(6, {"src": "^/privacy$", "dest": "/privacy.html"})
        self.refused(c, "expected 9 routes")

    def test_a_route_removed(self):
        c = real()
        del c["routes"][3]
        self.refused(c, "expected 9 routes")

    def test_a_route_changed(self):
        c = real()
        c["routes"][8]["dest"] = "/app.html"
        self.refused(c, "route 8")

    def test_a_header_added_to_a_route(self):
        c = real()
        c["routes"][2]["headers"]["Access-Control-Allow-Origin"] = "*"
        self.refused(c, "route 2")

    def test_a_security_header_added_without_this_file_knowing(self):
        c = real()
        c["routes"][0]["headers"]["Cross-Origin-Opener-Policy"] = "same-origin"
        self.refused(c, "route 0")

    def test_a_condition_added(self):
        c = real()
        c["routes"][8]["has"] = [{"type": "host", "value": "iakauntan.com"}]
        self.refused(c, "route 8")

    def test_the_404_route_not_a_list_of_extensions(self):
        c = real()
        c["routes"][7]["src"] = "^/assets/.*$"
        self.refused(c, "not a list of file extensions")

    def test_another_version(self):
        c = real()
        c["version"] = 2
        self.refused(c, "version 2")

    def test_a_header_nginx_would_not_keep_as_it_is(self):
        for bad in ['a"b', "a$b", "a\\b", "a\nb", "a{b"]:
            c = real()
            c["routes"][0]["headers"]["Referrer-Policy"] = bad
            self.refused(c, "Referrer-Policy header holds a character")

    def test_a_content_type_that_is_not_one(self):
        c = real()
        c["routes"][4]["headers"]["Content-Type"] = "json"
        self.refused(c, "content type")


class TheCommandLine(unittest.TestCase):
    def test_a_refusal_is_an_exit_of_one_and_writes_nothing(self):
        import subprocess
        import tempfile
        c = real()
        c["routes"].append({"src": "/x", "dest": "/y"})
        with tempfile.TemporaryDirectory() as d:
            bad = os.path.join(d, "bad.json")
            out = os.path.join(d, "out.conf")
            with open(bad, "w") as f:
                json.dump(c, f)
            p = subprocess.run([sys.executable, os.path.join(ROOT, "scripts/ci/nginx_conf.py"), bad, out],
                               capture_output=True, text=True)
            self.assertEqual(p.returncode, 1)
            self.assertIn("expected 9 routes", p.stderr)
            self.assertFalse(os.path.exists(out))


if __name__ == "__main__":
    unittest.main(verbosity=1)
