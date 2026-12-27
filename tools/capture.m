// capture <seconds> [deviceUID]: per-channel RMS of a Loopback device's pass-through input.
// Prints the device's output speaker layout (Audio MIDI Setup) first.  CAP_SERIES=1 adds a
// line per second with the loudest channel: start it, then play a channel test in any player.
#import <Foundation/Foundation.h>
#include "cap.h"
static void printLayout(AudioDeviceID dev) {
    AudioObjectPropertyAddress a = { kAudioDevicePropertyPreferredChannelLayout,
        kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &sz) || !sz) { printf("output layout: none\n"); return; }
    AudioChannelLayout *l = malloc(sz);
    if (!AudioObjectGetPropertyData(dev, &a, 0, NULL, &sz, l)) {
        printf("output layout:");
        for (UInt32 i = 0; i < l->mNumberChannelDescriptions; i++) {
            AudioChannelLabel lab = l->mChannelDescriptions[i].mChannelLabel;
            CFStringRef name = NULL; UInt32 ns = sizeof name;
            AudioFormatGetProperty(kAudioFormatProperty_ChannelShortName, sizeof lab, &lab, &ns, &name);
            printf(" %u:%s", i + 1, name ? [(__bridge NSString *)name UTF8String] : "?");
            if (name) CFRelease(name);
        }
        printf("\n");
    }
    free(l); fflush(stdout);
}
int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 2) { fprintf(stderr, "usage: capture <seconds> [deviceUID]\n"); return 1; }
    NSString *uid = argc > 2 ? @(argv[2]) : @"com.rogueamoeba.Loopback::E4AEE21E-86E7-442F-AA27-80D2A5060FD2";
    printLayout(devForUID(uid));
    if (getenv("CAP_SERIES")) gSeries = 0;
    capStart(uid, 12); [NSThread sleepForTimeInterval:atof(argv[1])]; capReport();
}}
