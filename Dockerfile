# SPI master verification service: Icarus Verilog + Yosys + FastAPI.
# Debian bookworm provides iverilog 11 and yosys 0.23 as distro packages.
FROM debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1

RUN apt-get update && apt-get install -y --no-install-recommends \
        iverilog \
        yosys \
        python3 \
        python3-pip \
        bash \
        ca-certificates \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

COPY requirements.txt /app/requirements.txt
RUN pip3 install --break-system-packages -r requirements.txt

# Project sources
COPY rtl      /app/rtl
COPY sim      /app/sim
COPY synth    /app/synth
COPY api      /app/api
COPY scripts  /app/scripts
RUN chmod +x /app/scripts/*.sh

# Writable artifact directory
RUN mkdir -p /app/results

EXPOSE 8000

# Single worker: the scripts share the results/ directory and are serialized
# by an in-process lock.
CMD ["uvicorn", "api.main:app", "--host", "0.0.0.0", "--port", "8000"]
