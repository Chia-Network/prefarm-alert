FROM golang:1 AS builder

COPY . /app
WORKDIR /app
RUN make build

# chia-internal-custody requires chia-blockchain 2.7.6
FROM chianetwork/chia-docker:2.7.6

# Add internal-custody to the venv provided by chia-docker
RUN . /chia-blockchain/venv/bin/activate && \
    pip install --extra-index-url https://pypi.chia.net/simple/ chia-internal-custody && \
    cic --help > /dev/null && python -m pip check

COPY --from=builder /app/bin/prefarm-alert /prefarm-alert

CMD ["/prefarm-alert"]
