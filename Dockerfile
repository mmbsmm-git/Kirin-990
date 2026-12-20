#!/usr/bin/env bash
# TAS-AN00 / Kirin 990 5G 内核编译容器（Ubuntu 20.04 focal）
# 选 focal 的理由：clang-r353983c 是 Android 10 时代的预编译二进制，
# 依赖 libncurses5 / libtinfo5 这类老库，20.04 之后默认源已移除；
# 同时华为 5.10 树的脚本里仍有 python2 残留，focal 顺手兜住。
#
# 首次构建推送到 GHCR，之后 workflow 直接 pull，跳过重复 apt。
FROM ubuntu:20.04

ENV DEBIAN_FRONTEND=noninteractive

COPY install-deps.sh /tmp/install-deps.sh
RUN bash /tmp/install-deps.sh && rm -f /tmp/install-deps.sh

# 工具链（clang-r353983c / gcc 4.9）不固化进镜像，由 build.sh 按需下载，
# 这样换版本时不用重建镜像、不用换 IMAGE_TAG。
RUN python2 --version && python3 --version && dtc --version

WORKDIR /workspace
CMD ["/bin/bash"]
