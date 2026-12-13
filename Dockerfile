FROM swift:6.2
WORKDIR /app
COPY Package.swift .
COPY Sources Sources
COPY Tests Tests
RUN swift test
