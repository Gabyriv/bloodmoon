# Connection.c sends two synthetic mouse events during LiStartConnection.
# Route only those through the session's input policy. Real pointer events
# still use the unmodified LiSendMouseMoveEvent in InputStream.c.
set_property(SOURCE src/Connection.c APPEND PROPERTY COMPILE_DEFINITIONS
    LiSendMouseMoveEvent=bm_wake_mouse)

# Observe the queue's final FEC reports. ControlStream.c still sends them.
set_property(SOURCE src/RtpVideoQueue.c APPEND PROPERTY COMPILE_DEFINITIONS
    connectionSendFrameFecStatus=bm_frame_fec_status)
