#!/bin/sh
# Build a driverless PCLm CUPS queue for HP Laser MFP 136a via ipp-usb (IPP-over-USB).
# Runs INSIDE the cups_hp container.
set -e
QUEUE="${QUEUE:-HP_Laser_MFP_136a}"
URI="${URI:-ipp://localhost:60000/ipp/print}"
ATTRS="${ATTRS:-/tmp/pclm_attrs.txt}"

PPD="/tmp/${QUEUE}.ppd"
driverless "$URI" > "$PPD"
# 打印机只宣告 image/urf（无 URF 生成过滤器）+ application/PCLm（有 rastertopclm），
# 追加 PCLm 过滤链与 cupsPclm* 属性，让 CUPS 把 PDF 转成 PCLm 发给打印机。
sed -i '/\*cupsFilter2: "image\/urf image\/urf/a *cupsFilter2: "application\/vnd.cups-raster application\/PCLm 0 rastertopclm"' "$PPD"
cat "$ATTRS" >> "$PPD"

lpadmin -p "$QUEUE" -E -v "$URI" -P "$PPD" -D "HP Laser MFP 136a" -L "HiNAS USB" -o printer-is-shared=true
cupsenable "$QUEUE"
cupsaccept "$QUEUE"
lpadmin -d "$QUEUE"
lpstat -p -d -v
