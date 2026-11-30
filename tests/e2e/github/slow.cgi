#!/bin/sh
# the answer of a slow server: 10 seconds without a byte, longer than the
# timeout of proxy-limits and far below the default timeout of the proxy
sleep 10
printf 'Content-Type: text/plain\r\n\r\nslow\n'
