# Hermes 容器映像：官方安裝腳本裝在 Ubuntu 24.04，以 hermes 使用者（uid 1000）運行。
# Hermes 本體版本策略：釘版策略見 README；更新前先備份 data/，出問題可整包回滾。
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      git curl xz-utils tar coreutils sudo locales tzdata ca-certificates libatomic1 \
 && rm -rf /var/lib/apt/lists/*

# 第一個一般使用者 → uid 1000；主機端 data/ 需 chown 1000:1000（部署腳本已處理）。
RUN useradd -m -s /bin/bash hermes

USER hermes
WORKDIR /home/hermes

# 官方安裝：先下載再執行（不盲跑 pipe）；無頭伺服器不需要瀏覽器自動化。
RUN curl -fsSL --retry 5 --retry-all-errors https://hermes-agent.nousresearch.com/install.sh -o /tmp/install.sh \
 && bash /tmp/install.sh --non-interactive --no-gateway-service --skip-browser

ENV PATH="/home/hermes/.local/bin:${PATH}"

COPY --chown=hermes:hermes entrypoint.sh /entrypoint.sh
ENTRYPOINT ["/entrypoint.sh"]
# 實際子指令由 docker-compose.yml 的 command 提供（預設 gateway run）。
