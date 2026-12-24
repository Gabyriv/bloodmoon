#include "audio.h"
#include <AudioToolbox/AudioToolbox.h>
#include <stdio.h>

static AudioUnit output;

static OSStatus render(void *context, AudioUnitRenderActionFlags *flags,
                       const AudioTimeStamp *time, UInt32 bus, UInt32 frames,
                       AudioBufferList *buffers) {
    (void)context;
    (void)flags;
    (void)time;
    (void)bus;
    if (!buffers || buffers->mNumberBuffers != 1 || !buffers->mBuffers[0].mData ||
        buffers->mBuffers[0].mDataByteSize < frames * 2 * sizeof(float)) return kAudio_ParamError;
    bm_audio_render(buffers->mBuffers[0].mData, frames);
    return noErr;
}

bool bm_output_start(void) {
    AudioComponentDescription type = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_DefaultOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
    };
    AudioComponent component = AudioComponentFindNext(NULL, &type);
    if (!component) return false;
    AudioStreamBasicDescription format = {
        .mSampleRate = 48000, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
        .mBytesPerPacket = 2 * sizeof(float), .mFramesPerPacket = 1,
        .mBytesPerFrame = 2 * sizeof(float), .mChannelsPerFrame = 2, .mBitsPerChannel = 32,
    };
    AURenderCallbackStruct callback = {render, NULL};
    OSStatus error = AudioComponentInstanceNew(component, &output);
    if (!error) error = AudioUnitSetProperty(output, kAudioUnitProperty_StreamFormat,
        kAudioUnitScope_Input, 0, &format, sizeof(format));
    if (!error) error = AudioUnitSetProperty(output, kAudioUnitProperty_SetRenderCallback,
        kAudioUnitScope_Input, 0, &callback, sizeof(callback));
    if (!error) error = AudioUnitInitialize(output);
    if (!error) error = AudioOutputUnitStart(output);
    if (!error) return true;
    fprintf(stderr, "Core Audio output failed (%d).\n", (int)error);
    bm_output_stop();
    return false;
}

void bm_output_stop(void) {
    if (!output) return;
    AudioOutputUnitStop(output);
    AudioUnitUninitialize(output);
    AudioComponentInstanceDispose(output);
    output = NULL;
}
