#!/usr/bin/env bash
# ECW -> GeoTIFF (COG) Linux-ზე, Docker-ით. სისტემის GDAL და QGIS არ იცვლება.
#
#   bash ecw2tif.sh ფაილი.ecw [შედეგი.tif] [EPSG:კოდი]
#   ECW_LOSSLESS=1 bash ecw2tif.sh ფაილი.ecw     # უდანაკარგო შეკუმშვა, გაცილებით დიდი ფაილი
#
# პირველ გაშვებაზე აგებს Docker image-ს (საჭიროა ინტერნეტი, რამდენიმე წუთი), მერე ინტერნეტი აღარ სჭირდება.
# კითხულობს მხოლოდ ECW-ის მე-2 ვერსიას: ძველი SDK 3.3 მე-3 ვერსიას ვერ ხსნის.
# SDK 3.3-ს საკუთარი ლიცენზია აქვს, გამოყენებამდე გადახედე:
# https://github.com/dillylama/ecw-gdal-build/blob/main/ECW-SDK-3.3-LICENSE.txt
# აგების ნაბიჯები აღებულია აქედან: https://github.com/dillylama/ecw-gdal-build (GPL-3.0)
set -euo pipefail
IMAGE=ecw2tif:gdal3.13.3-sdk3.3

[ $# -ge 1 ] || { sed -n '2,5p' "$0"; exit 1; }
IN=$(realpath -- "$1")
OUT=$(realpath -m -- "${2:-${IN%.*}.tif}")
SRS=${3:-}
[ -f "$IN" ] || { echo "ფაილი ვერ ვიპოვე: $IN"; exit 1; }
[ ! -e "$OUT" ] || { echo "უკვე არსებობს, არ გადავაწერ: $OUT"; exit 1; }
[ -d "$(dirname "$OUT")" ] || { echo "საქაღალდე არ არსებობს: $(dirname "$OUT")"; exit 1; }

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "ვაგებ Docker image-ს, მხოლოდ პირველად..."
  docker build -t "$IMAGE" - <<'DOCKER'
FROM ghcr.io/osgeo/gdal:ubuntu-small-3.13.3@sha256:64250faf833c06d4b21afce4c27190039ba7ab58d70f0eebc87cf77d929c0b40 AS build
RUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends git curl ca-certificates cmake make g++ >/dev/null
# ECW SDK 3.3 (2006): ძველი C++, ამიტომ gnu++98 და -fpermissive
RUN git clone -q https://github.com/makinacorpus/libecw.git /b/libecw && cd /b/libecw \
 && git checkout -q d5bef9682e05f3b044d7e5a19665efa27ff62c7c && mkdir -p /opt/ecw/include \
 && (./configure CFLAGS="-O2 -w -fpermissive -fcommon" CXXFLAGS="-O2 -w -std=gnu++98 -fpermissive -fcommon" \
      --enable-shared --disable-static --prefix=/opt/ecw && make -j"$(nproc)" && make install) >/b/sdk.log 2>&1 \
 || { tail -40 /b/sdk.log; exit 1; }
# GDAL-ის ECW დრაივერი, იმავე ვერსიის კოდიდან, ცალკე მოდულად
RUN curl -sfL -o /b/gdal.tgz https://github.com/OSGeo/gdal/releases/download/v3.13.3/gdal-3.13.3.tar.gz \
 && echo "5e0c388d83da2d686cc00a40272882432cdb54edff43d4af173e532844a0a0ea  /b/gdal.tgz" | sha256sum -c - \
 && mkdir /b/gdal && tar xzf /b/gdal.tgz -C /b/gdal --strip-components=1
RUN (cmake -S /b/gdal/frmts/ecw -B /b/p -DCMAKE_PREFIX_PATH=/usr -DECW_ROOT=/opt/ecw \
      -DCMAKE_INCLUDE_PATH=/opt/ecw/include -DCMAKE_LIBRARY_PATH=/opt/ecw/lib \
      -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_FLAGS="-fpermissive -w" && cmake --build /b/p -j"$(nproc)") >/b/plugin.log 2>&1 \
 || { tail -40 /b/plugin.log; exit 1; }

FROM ghcr.io/osgeo/gdal:ubuntu-small-3.13.3@sha256:64250faf833c06d4b21afce4c27190039ba7ab58d70f0eebc87cf77d929c0b40
COPY --from=build /opt/ecw/lib /opt/ecw/lib
COPY --from=build /b/p/gdal_ECW_JP2ECW.so /plugins/
RUN echo /opt/ecw/lib > /etc/ld.so.conf.d/ecw.conf && ldconfig
ENV GDAL_DRIVER_PATH=/plugins
RUN gdalinfo --formats | grep -q "ECW -raster-"
DOCKER
fi

# ორიგინალი მხოლოდ წასაკითხად ეძლევა, კონტეინერს ინტერნეტი არ აქვს.
gdal() {
  docker run --rm --network none --user "$(id -u):$(id -g)" \
    --mount type=bind,source="$IN",target=/in.ecw,readonly \
    --mount type=bind,source="$(dirname "$OUT")",target=/out "$IMAGE" "$@"
}

gdal gdalinfo /in.ecw >/dev/null || { echo "ვერ გაიხსნა. შეიძლება ECW-ის მე-3 ვერსიაა."; exit 1; }

ARGS=(-of COG -co BIGTIFF=IF_SAFER -co NUM_THREADS=ALL_CPUS)
if [ -n "${ECW_LOSSLESS:-}" ]; then ARGS+=(-co COMPRESS=DEFLATE -co PREDICTOR=YES); else ARGS+=(-co COMPRESS=JPEG -co QUALITY=85); fi
[ -z "$SRS" ] || ARGS+=(-a_srs "$SRS")

# ჯერ დროებითი სახელით, რომ შეწყვეტილი ფაილი მზა შედეგი არ გეგონოს.
PART=".ecw2tif-$$.tif"
trap 'rm -f -- "$(dirname "$OUT")/$PART"*' EXIT
gdal gdal_translate "${ARGS[@]}" /in.ecw "/out/$PART"
mv -n -- "$(dirname "$OUT")/$PART" "$OUT"
echo "მზადაა: $OUT ($(du -h -- "$OUT" | cut -f1))"
