import statistics
import unittest
from unittest import mock

import app


class ScoreTest(unittest.TestCase):
    def test_after_returns_what_before_returns(self):
        for row in range(200):
            self.assertEqual(app.score_before(row), app.score_after(row), row)

    def test_after_does_not_recompute_the_statistics(self):
        with mock.patch.object(statistics, "pstdev", side_effect=AssertionError):
            app.SCORERS["after"](1)

    def test_requests_are_bounded(self):
        for target in ("/score", "/score?rows=x", "/score?rows=0", "/score?rows=1001"):
            self.assertEqual(app.respond(target, app.score_after)[0], 400, target)
        self.assertEqual(app.respond("/score?rows=3", app.score_after)[0], 200)
        self.assertEqual(app.respond("/healthz", app.score_after), (200, "ok\n"))


if __name__ == "__main__":
    unittest.main()
