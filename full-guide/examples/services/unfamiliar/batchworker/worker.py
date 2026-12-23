"""Run a batch of inference jobs against a model server.

The nightly scoring run hands a list of jobs to run_batch. Each job calls the
model once and saves the answer. The report decides what is run again the next
night: only jobs listed as failed are retried.
"""

import asyncio
from dataclasses import dataclass, field
from typing import Awaitable, Callable


@dataclass(frozen=True)
class Job:
    id: str
    prompt: str


@dataclass
class Report:
    done: list[str] = field(default_factory=list)
    failed: dict[str, str] = field(default_factory=dict)  # id -> reason

    def summary(self) -> str:
        return f"{len(self.done)} done, {len(self.failed)} failed"


Model = Callable[[str], Awaitable[str]]
Save = Callable[[str, str], Awaitable[None]]


async def run_job(job: Job, model: Model, save: Save, slots: asyncio.Semaphore,
                  timeout: float) -> None:
    async with slots:
        async with asyncio.timeout(timeout):
            answer = await model(job.prompt)
        await save(job.id, answer)


async def run_batch(jobs: list[Job], model: Model, save: Save,
                    concurrency: int = 4, timeout: float = 30.0) -> Report:
    """Run every job, at most `concurrency` at a time, and report."""
    report = Report()
    slots = asyncio.Semaphore(concurrency)
    tasks = {}
    for job in jobs:
        if not job.prompt.strip():
            report.failed[job.id] = "empty prompt"
            continue
        tasks[asyncio.create_task(run_job(job, model, save, slots, timeout))] = job

    if tasks:
        await asyncio.wait(tasks)
    for task, job in tasks.items():
        report.done.append(job.id)
    return report
