#!/bin/sh
# Build a driverless URF CUPS queue for HP Laser MFP 136a via ipp-usb (IPP-over-USB).
# Requires /usr/lib/cups/filter/rastertourf (custom filter: CUPS raster -> Apple URF).
# Runs INSIDE the cups_hp container.
set -e
QUEUE="${QUEUE:-HP_Laser_MFP_136a}"
URI="${URI:-ipp://localhost:60000/ipp/print}"
PPD="/tmp/${QUEUE}.ppd"

test -x /usr/lib/cups/filter/rastertourf || { echo "rastertourf filter missing" >&2; exit 1; }

driverless "$URI" > "$PPD"
# 打印机只宣告 image/urf（无 URF 生成过滤器）与 PCLm（实测固件 document-format-error）；
# 追加 CUPS raster -> image/urf 的过滤链，用自编 rastertourf 过滤器输出 URF。
grep -q 'rastertourf' "$PPD" || \
  sed -i '/\*cupsFilter2: "image\/urf image\/urf/a *cupsFilter2: "application\/vnd.cups-raster image\/urf 0 rastertourf"' "$PPD"

lpadmin -p "$QUEUE" -E -v "$URI" -P "$PPD" -D "HP Laser MFP 136a" -L "HiNAS USB" -o printer-is-shared=true
cupsenable "$QUEUE"
cupsaccept "$QUEUE"
lpadmin -d "$QUEUE"
lpstat -p -d -v
