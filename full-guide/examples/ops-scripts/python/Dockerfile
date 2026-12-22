# The job cleaner image. Build with this directory as the build context; the
# hash-pinned kubernetes client requirements are a copy of the ones 11.14 uses:
#   docker build -t p08-08-job-cleaner:1 ops-scripts/python
# python:3.12-slim, pinned by index digest (3.12.16 on Debian trixie when checked).
FROM python:3.12-slim@sha256:d348349087e79cfc52b4a3eda389c62ff9cee8f71f01cafb9e0f4e3e7eb70c14
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
COPY cleaner-requirements.txt /tmp/requirements.txt
# --require-hashes: pip installs only files whose SHA-256 is in the file.
# pip then removes itself: the cleaner installs nothing when it runs.
RUN pip install --no-cache-dir --disable-pip-version-check --require-hashes -r /tmp/requirements.txt \
    && rm /tmp/requirements.txt \
    && python -m pip uninstall --yes --disable-pip-version-check pip
COPY kube_ops.py clean_jobs.py /app/
USER 65532:65532
WORKDIR /app
ENTRYPOINT ["python", "/app/clean_jobs.py"]
