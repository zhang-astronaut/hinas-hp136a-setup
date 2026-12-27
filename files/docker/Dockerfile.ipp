FROM cups_hp:136a
COPY root/usr/sbin/ipp-usb /usr/sbin/ipp-usb
COPY root/usr/share/ipp-usb /usr/share/ipp-usb
COPY root/etc/ipp-usb /etc/ipp-usb
COPY start-cups.sh /usr/local/bin/start-cups.sh
RUN chmod 755 /usr/sbin/ipp-usb /usr/local/bin/start-cups.sh
