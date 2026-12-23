# The scoring service, standard library only. The tests run during the build.
# python 3.15.3-slim
FROM python@sha256:0f67aa500f18586fe4e9bb124c4431661e28e5254fddab76027fc8b8fc751b8a
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /app
COPY app.py test_app.py ./
RUN python -m unittest -q
USER 65532:65532
CMD ["python", "app.py"]
