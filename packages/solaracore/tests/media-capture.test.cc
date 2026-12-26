#include "../ios/MediaCaptureSwitch.h"
#include <cassert>

int main() {
  for (auto name : {"--use-fake-ui-for-media-stream", "-use-fake-ui-for-media-stream=1",
                    " --auto-accept-camera-and-microphone-capture=true",
                    "--auto-accept-camera-and-microphone-capture"})
    assert(AutoAcceptsMedia(name));
  for (auto name : {"--use-fake-device-for-media-stream", "--mute-audio", "--use-fake-ui-for-media-stream-other", ""})
    assert(!AutoAcceptsMedia(name));
}
