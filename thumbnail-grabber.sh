#!/bin/bash
while true; do
    if pgrep -f "gst-launch" > /dev/null; then
        gst-launch-1.0 videotestsrc num-buffers=1 ! \
            videoconvert ! \
            videoscale ! \
            video/x-raw,width=320,height=180 ! \
            jpegenc quality=85 ! \
            filesink location=/tmp/preview.jpg 2>/dev/null
    fi
    sleep 10
done
