# DNS-01 challenge sidecar.
#
# No pip install: the service uses only the Python standard library. That keeps
# the image small, the build offline-capable, and the dependency surface of a
# component that holds a DNS API key at zero.

FROM python:3.13-slim

# Non-root, and it owns nothing it does not need to.
RUN useradd --create-home --uid 10001 dnshttpreq

WORKDIR /app
COPY --chown=dnshttpreq:dnshttpreq app.py ./
COPY --chown=dnshttpreq:dnshttpreq drivers/ ./drivers/

USER dnshttpreq

ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    PORT=8080

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
    CMD python -c "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8080/health', timeout=3).status==200 else 1)"

CMD ["python", "app.py"]
