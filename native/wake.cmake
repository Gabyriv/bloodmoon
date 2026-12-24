# Connection.c sends two synthetic mouse events during LiStartConnection.
# Route only those through the session's input policy. Real pointer events
# still use the unmodified LiSendMouseMoveEvent in InputStream.c.
set_property(SOURCE src/Connection.c APPEND PROPERTY COMPILE_DEFINITIONS
    LiSendMouseMoveEvent=bm_wake_mouse)
