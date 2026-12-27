#!/bin/sh
# Start ipp-usb (IPP-over-USB + eSCL gateway) in the background, then CUPS in foreground.
/usr/sbin/ipp-usb standalone > /var/log/ipp-usb.log 2>&1 &
exec /usr/sbin/cupsd -f
