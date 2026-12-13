# SPDX-License-Identifier: Apache-2.0 WITH SHL-2.1
# Image for the profile and checkpoint steps on the cluster (prep.sbatch): QEMU with plugins (the version
# bin/installation/qemu-install.sh installs on the PC), SimPoint 3.2 (as simpoint-install.sh builds it), and the tools
# profile.sh and checkpoint.sh call (gcc and glib for the plugins, a bare-metal RISC-V gcc for the ROI markers, dtc,
# cpio, python3 for mkrestore.py, zstd).  Built on the PC and converted for Apptainer on the cluster:
#   docker build -f qemu.Dockerfile -t wally-qemu:11.0.2 . && docker save wally-qemu:11.0.2 | zstd > wally-qemu.tar.zst
#   (cluster.sh qemu-image does the rest)
FROM debian:trixie
ARG QEMU_VERSION=v11.0.2
ARG JOBS=4
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      build-essential pkg-config libglib2.0-dev libpixman-1-dev ninja-build python3 python3-venv python3-setuptools \
      flex bison git ca-certificates wget device-tree-compiler cpio zstd gcc-riscv64-unknown-elf binutils-riscv64-unknown-elf \
    && rm -rf /var/lib/apt/lists/*
RUN git clone --depth 1 --branch $QEMU_VERSION https://github.com/qemu/qemu /tmp/qemu \
    && cd /tmp/qemu && ./configure --target-list=riscv64-softmmu --prefix=/opt/qemu --enable-plugins \
         --disable-docs --disable-werror \
    && make -j $JOBS && make install && test -f /opt/qemu/include/qemu-plugin.h && rm -rf /tmp/qemu
RUN cd /tmp && wget -nv -O simpoint.tar.gz https://cseweb.ucsd.edu/~calder/simpoint/releases/SimPoint.3.2.tar.gz \
    && echo "ec86447ebc58966ed53d9291fa7e154b843ae24181aefed79cda3f1f0c09e132  simpoint.tar.gz" | sha256sum -c - \
    && tar xzf simpoint.tar.gz \
    && make -C SimPoint.3.2/analysiscode simpoint \
         CXX="g++ -std=c++98 -include iostream -include cstring -include cstdlib -include climits" \
    && cp SimPoint.3.2/analysiscode/simpoint /opt/qemu/bin/ && rm -rf /tmp/SimPoint.3.2 /tmp/simpoint.tar.gz
# profile.sh and checkpoint.sh compile the plugins with -I"$RISCV/include"
ENV PATH=/opt/qemu/bin:$PATH RISCV=/opt/qemu
