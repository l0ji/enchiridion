#!/bin/sh
exec /usr/bin/socat STDIO UNIX-CONNECT:/run/browser/worker.sock
