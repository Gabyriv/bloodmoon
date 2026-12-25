# Connection.c sends two synthetic mouse events during LiStartConnection.
# Route only those through the session's input policy. Real pointer events
# still use the unmodified LiSendMouseMoveEvent in InputStream.c.
set_property(SOURCE src/Connection.c APPEND PROPERTY COMPILE_DEFINITIONS
    LiSendMouseMoveEvent=bm_wake_mouse)

# Observe accepted video blocks after authentication and queue processing.
# The queue and control-stream feedback paths run unchanged.
set_property(SOURCE src/VideoStream.c APPEND PROPERTY COMPILE_DEFINITIONS
    RtpvAddPacket=bm_queue_video_packet)
