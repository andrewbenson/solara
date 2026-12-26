#pragma once

#include <string_view>

inline bool AutoAcceptsMedia(std::string_view argument) {
  auto first = argument.find_first_not_of(" \t\r\n\f\v");
  if (first == argument.npos || argument[first] != '-') return false;
  argument.remove_prefix(first + 1);
  if (!argument.empty() && argument.front() == '-') argument.remove_prefix(1);
  auto name = argument.substr(0, argument.find_first_of("= \t\r\n\f\v"));
  return name == "use-fake-ui-for-media-stream" ||
         name == "auto-accept-camera-and-microphone-capture";
}
