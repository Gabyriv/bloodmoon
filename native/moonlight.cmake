# Connection.c sends two synthetic mouse events during LiStartConnection.
# Route only those through the session's input policy. Real pointer events
# still use the unmodified LiSendMouseMoveEvent in InputStream.c.
set_property(SOURCE src/Connection.c APPEND PROPERTY COMPILE_DEFINITIONS
    LiSendMouseMoveEvent=bm_wake_mouse)

# Mark the handshake thread so both its nonblocking connect and its
# response waits can observe LiInterruptConnection.
set_property(SOURCE src/Connection.c APPEND PROPERTY COMPILE_DEFINITIONS
    performRtspHandshake=bm_rtsp_handshake)
set_property(SOURCE src/PlatformSockets.c APPEND PROPERTY COMPILE_DEFINITIONS
    poll=bm_socket_poll)
# After a refused connection, the RTSP worker sleeps before trying again.
# Open the connection for its next request while the current one is in flight.
set_property(SOURCE src/RtspConnection.c APPEND PROPERTY COMPILE_DEFINITIONS
    PltSleepMs=bm_rtsp_retry_wait connectTcpSocket=bm_rtsp_connect)

# Observe accepted video blocks after authentication and queue processing.
# The queue and control-stream feedback paths run unchanged.
set_property(SOURCE src/VideoStream.c APPEND PROPERTY COMPILE_DEFINITIONS
    RtpvAddPacket=bm_queue_video_packet)

# Only the two RTP streams wait for media and send periodic UDP pings.
# Keep the control stream's final delivery and disconnect logic intact.
set_property(SOURCE src/AudioStream.c APPEND PROPERTY COMPILE_DEFINITIONS
    recvUdpSocket=bm_audio_receive PltJoinThread=bm_audio_join
    PltSleepMsInterruptible=bm_ping_wait)
# Hook setNonFatalRecvTimeoutMs there too, along with a local of its caller.
set_property(SOURCE src/AudioStream.c APPEND PROPERTY COMPILE_OPTIONS
    -include "${CMAKE_CURRENT_LIST_DIR}/audio_stream.h")
set_property(SOURCE src/VideoStream.c APPEND PROPERTY COMPILE_DEFINITIONS
    setNonFatalRecvTimeoutMs=bm_video_timeout PltJoinThread=bm_video_join
    PltSleepMsInterruptible=bm_ping_wait)

# Only the completed video units can use short burst headroom. Keep the
# packet, audio, input and control queues on their original limits.
set_property(SOURCE src/VideoDepacketizer.c APPEND PROPERTY COMPILE_DEFINITIONS
    LbqInitializeLinkedBlockingQueue=bm_init_video_queue
    LbqOfferQueueItem=bm_offer_video_unit)

# Raise the QoS class of the media threads where each thread names itself.
set_property(SOURCE src/Platform.c APPEND PROPERTY COMPILE_DEFINITIONS
    pthread_setname_np=bm_name_thread)

# The two gamepad decisions are inside the core's private input queue.
# Patch only a build copy. A failed patch must not leave a usable output.
set(bm_input "${CMAKE_CURRENT_BINARY_DIR}/InputStream.c")
set(bm_patch "${CMAKE_CURRENT_LIST_DIR}/gamepad.patch")
add_custom_command(OUTPUT "${bm_input}"
    COMMAND /usr/bin/patch -s -f -F0 -i "${bm_patch}" -o "${bm_input}.tmp" "${CMAKE_CURRENT_SOURCE_DIR}/src/InputStream.c"
    COMMAND "${CMAKE_COMMAND}" -E rename "${bm_input}.tmp" "${bm_input}"
    DEPENDS src/InputStream.c "${bm_patch}" VERBATIM)
set_source_files_properties(src/InputStream.c PROPERTIES HEADER_FILE_ONLY ON)
cmake_language(DEFER CALL target_sources moonlight-common-c PRIVATE "${bm_input}")

# Let an accepted button or key end the sender's pending motion wait.
set_property(SOURCE "${bm_input}" APPEND PROPERTY COMPILE_DEFINITIONS
    PltSleepMs=bm_input_wait
    sendInputPacketOnControlStream=bm_send_input)
