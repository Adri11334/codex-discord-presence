ARG SWIFT_IMAGE=swift:6.2@sha256:27e5cc21c07d96c69772d5ac5051c96fbb5c0ea4732ffcc598f173d8a29e4670
FROM ${SWIFT_IMAGE}
WORKDIR /app
COPY Package.swift .
COPY Sources Sources
COPY Tests Tests
RUN swift --version && swift build --build-tests
# The Linux XCTest runner can stall between cases under Docker on ARM.
# Isolate each case and select one CPU from the builder's allowed set.
RUN cpu=$(awk '/^Cpus_allowed_list:/{print $2}' /proc/self/status | cut -d, -f1 | cut -d- -f1) && \
    timeout -k 5s 120s taskset -c "$cpu" swift test --skip-build --parallel --num-workers 1
