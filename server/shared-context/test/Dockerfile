# Test-only disposable Linux host; not a supported deployment image.
FROM python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016
RUN apt-get update && apt-get install -y --no-install-recommends git curl ca-certificates bash libatomic1 libstdc++6 && rm -rf /var/lib/apt/lists/*
RUN mkdir -p /proof && chown 501:20 /proof && chmod 700 /proof
USER 501:20
ENV HOME=/proof/home TMPDIR=/proof/tmp
WORKDIR /proof
