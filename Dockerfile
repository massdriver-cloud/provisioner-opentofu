ARG OPENTOFU_VERSION=1.10.1
ARG CHECKOV_VERSION=3.2.530
ARG RUN_IMG=debian:13.5-slim
ARG USER=massdriver
ARG UID=10001

FROM ${RUN_IMG} AS build
ARG OPENTOFU_VERSION
ARG CHECKOV_VERSION
# set automatically by buildx to the platform being built (amd64, arm64)
ARG TARGETARCH

# install opentofu, yq, massdriver cli, kubectl
# checkov names its amd64 release X86_64 rather than amd64
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl unzip make jq && \
    rm -rf /var/lib/apt/lists/* && \
    curl -s https://api.github.com/repos/massdriver-cloud/xo/releases/latest | jq -r --arg arch "linux-${TARGETARCH}" '.assets[] | select(.name | contains($arch)) | .browser_download_url' | xargs curl -sSL -o xo.tar.gz && tar -xvf xo.tar.gz -C /tmp && mv /tmp/xo /usr/local/bin/ && rm *.tar.gz && \
    curl -s https://api.github.com/repos/massdriver-cloud/mass/releases/latest | jq -r --arg arch "linux-${TARGETARCH}" '.assets[] | select(.name | contains($arch)) | .browser_download_url' | xargs curl -sSL -o mass.tar.gz && tar -xzf mass.tar.gz -C /usr/local/bin mass && rm mass.tar.gz && \
    curl -sSL https://github.com/opentofu/opentofu/releases/download/v${OPENTOFU_VERSION}/tofu_${OPENTOFU_VERSION}_linux_${TARGETARCH}.zip > opentofu.zip && unzip opentofu.zip && mv tofu /usr/local/bin/ && rm *.zip && \
    CHECKOV_ARCH=$([ "$TARGETARCH" = "amd64" ] && echo X86_64 || echo "$TARGETARCH") && \
    curl -sSL https://github.com/bridgecrewio/checkov/releases/download/${CHECKOV_VERSION}/checkov_linux_${CHECKOV_ARCH}.zip > checkov.zip && unzip checkov.zip && mv dist/checkov /usr/local/bin/ && rm *.zip

FROM ${RUN_IMG}
ARG USER
ARG UID

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates jq git openssh-client && \
    rm -rf /var/lib/apt/lists/*

RUN mkdir -p -m 777 /massdriver

RUN useradd \
    --create-home \
    --shell /bin/bash \
    --uid ${UID} \
    ${USER} && \
    chown -R ${USER}:${USER} /massdriver

COPY --from=build /usr/local/bin/xo /usr/local/bin/xo
COPY --from=build /usr/local/bin/mass /usr/local/bin/mass
COPY --from=build /usr/local/bin/tofu /usr/local/bin/tofu
COPY --from=build /usr/local/bin/checkov /usr/local/bin/checkov
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
COPY stash.sh /usr/local/bin/stash.sh

USER ${USER}

ENV MASSDRIVER_PROVISIONER=opentofu

WORKDIR /massdriver

ENTRYPOINT ["entrypoint.sh"]
