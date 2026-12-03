# Personal MySQL and PostgreSQL build

This branch is based on Sequel Ace 6.1.0. Use the usual MySQL connection window or choose **File → New PostgreSQL Connection…**. Each PostgreSQL window owns a session and supports TCP connections, saved connection settings, a database picker, schema-qualified table previews, and a single SQL statement per run. Use SQL for writes. The result grid previews the first 1,000 rows. Switching databases opens a new session. Finish any transaction before switching. To store a password in the macOS Keychain, enable **Save password in Keychain** and click **Save connection**. Otherwise typed passwords stay in memory. Selecting a saved connection with a private CA requires choosing its PEM file again.

TLS defaults to full certificate and hostname verification with the CA bundle at `/etc/ssl/cert.pem`. You can supply a private CA in the connection form. Plain TCP is available for local development. PostgreSQL SSH connections currently require an external tunnel, and streaming COPY requires psql.

## Build on the Mac that will run the app

Install Xcode and Homebrew OpenSSL 3. From the repository root, run the following commands. The first builds a native-architecture libpq from a checksum-pinned PostgreSQL source release. Xcode embeds it alongside the OpenSSL libraries shipped with Sequel Ace.

```sh
Frameworks/PostgreSQL/build-libpq.sh
xcodebuild -project sequel-ace.xcodeproj -scheme 'Sequel Ace Debug' \
  -destination "platform=macOS,arch=$(uname -m)" \
  -derivedDataPath build/dual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= \
  CODE_SIGN_STYLE=Manual GENERATE_PKGINFO_FILE=NO build
open 'build/dual/Build/Products/Debug/Sequel Ace.app'
```

The fork has its own bundle identifier. These commands produce a locally signed personal build. The libpq source license is copied into the app. A distributable release requires its own packaging and signing.

## Integration tests

The Unit Tests scheme includes a live PostgreSQL test. Set `TEST_RUNNER_SA_PG_TEST_PORT` to a disposable local PostgreSQL server with a `postgres` login and local trust authentication. To exercise certificate and hostname verification, set `TEST_RUNNER_SA_PG_TEST_CA` to the fixture CA and use a server certificate valid for `127.0.0.1` only. The existing MySQL integration tests accept `TEST_RUNNER_SPMYSQL_TEST_HOST`, `TEST_RUNNER_SPMYSQL_TEST_PORT`, `TEST_RUNNER_SPMYSQL_TEST_USER`, and `TEST_RUNNER_SPMYSQL_TEST_PASSWORD`. Those tests create and drop databases on the supplied MySQL server.
