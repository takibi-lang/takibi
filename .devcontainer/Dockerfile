# GitHub issue #2910: the Microsoft Ubuntu 26.04 base (user vscode, sudo, zsh,
# git) with the system packages of apt-packages.txt, so that a rebuilt
# container reuses this layer. devcontainer.json has everything else. Docker
# keeps the layer until this file or apt-packages.txt changes; "Rebuild
# Container Without Cache" takes newer packages.
FROM mcr.microsoft.com/devcontainers/base:ubuntu26.04

COPY apt-packages.txt /tmp/apt-packages.txt

# opam first and without its recommends, which are a second OCaml, darcs and
# mercurial. The groups are for the boards' USB and serial devices.
RUN export DEBIAN_FRONTEND=noninteractive \
    && apt-get update \
    && apt-get install -y --no-install-recommends opam \
    && sed 's/#.*//' /tmp/apt-packages.txt | xargs apt-get install -y \
    && usermod -aG plugdev,dialout vscode \
    && rm -rf /var/lib/apt/lists/* /tmp/apt-packages.txt
