FROM swift:6.2@sha256:27e5cc21c07d96c69772d5ac5051c96fbb5c0ea4732ffcc598f173d8a29e4670
WORKDIR /app
COPY Package.swift .
COPY Sources Sources
COPY Tests Tests
RUN swift test
