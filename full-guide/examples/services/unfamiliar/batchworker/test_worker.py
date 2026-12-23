import asyncio
import unittest

from worker import Job, run_batch


class RunBatchTest(unittest.IsolatedAsyncioTestCase):
    async def test_saves_every_answer(self):
        saved = {}

        async def model(prompt):
            return prompt.upper()

        async def save(job_id, answer):
            saved[job_id] = answer

        report = await run_batch([Job("a", "one"), Job("b", "two")], model, save)
        self.assertEqual(report.done, ["a", "b"])
        self.assertEqual(saved, {"a": "ONE", "b": "TWO"})
        self.assertEqual(report.summary(), "2 done, 0 failed")

    async def test_bounds_concurrency(self):
        running = peak = 0

        async def model(prompt):
            nonlocal running, peak
            running += 1
            peak = max(peak, running)
            await asyncio.sleep(0)
            running -= 1
            return prompt

        async def save(job_id, answer):
            pass

        await run_batch([Job(str(i), "x") for i in range(9)], model, save, concurrency=3)
        self.assertEqual(peak, 3)


if __name__ == "__main__":
    unittest.main()
