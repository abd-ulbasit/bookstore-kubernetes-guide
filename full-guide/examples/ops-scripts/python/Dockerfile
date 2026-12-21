# The job cleaner image. Build with this directory as the build context; the
# hash-pinned kubernetes client requirements are a copy of the ones 11.14 uses:
#   docker build -t p08-08-job-cleaner:1 ops-scripts/python
# python:3.12-slim, pinned by index digest (3.12.16 on Debian trixie when checked).
FROM python:3.12-slim@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
COPY cleaner-requirements.txt /tmp/requirements.txt
# --require-hashes: pip installs only files whose SHA-256 is in the file.
RUN pip install --no-cache-dir --disable-pip-version-check --require-hashes -r /tmp/requirements.txt \
    && rm /tmp/requirements.txt
COPY kube_ops.py clean_jobs.py /app/
USER 65532:65532
WORKDIR /app
ENTRYPOINT ["python", "/app/clean_jobs.py"]
