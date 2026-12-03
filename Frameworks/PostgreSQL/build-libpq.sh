#!/bin/bash
# Prepare the native PostgreSQL client for a personal Sequel Ace build.
set -euo pipefail
version=16.16
digest=9d5cd8633043b75740d5d59749c6b7365e6aeb53c47098b1a5e80bb18f87881a
root=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
archive="postgresql-$version.tar.bz2"
curl -fLSs --retry 3 "https://ftp.postgresql.org/pub/source/v$version/$archive" -o "$archive"
echo "$digest  $archive" | shasum -a 256 -c -
tar -xf "$archive"
cd "postgresql-$version"
ssl=$(brew --prefix openssl@3)
export MACOSX_DEPLOYMENT_TARGET=13.5
./configure --prefix="$work/sdk" --with-ssl=openssl --without-icu --without-readline --without-zlib \
    CPPFLAGS="-I$ssl/include" LDFLAGS="-L$ssl/lib -Wl,-headerpad_max_install_names"
make -s -j4 -C src/interfaces/libpq all
make -s -C src/interfaces/libpq install
mkdir -p "$root/build/include"
cp "$work/sdk/include/libpq-fe.h" src/include/postgres_ext.h "$root/build/include/"
cp src/include/pg_config_ext.h "$root/build/include/"
cp -L "$work/sdk/lib/libpq.dylib" "$root/build/libpq.dylib"
cp COPYRIGHT "$root/build/PostgreSQL-LICENSE"
lib="$root/build/libpq.dylib"
install_name_tool -id @rpath/libpq.dylib "$lib"
for dep in $(otool -L "$lib" | awk '/\/lib(ssl|crypto)\.3\.dylib / {print $1}'); do
    install_name_tool -change "$dep" "@loader_path/SPMySQL.framework/Versions/A/$(basename "$dep")" "$lib"
done
codesign --force --sign - "$lib"
