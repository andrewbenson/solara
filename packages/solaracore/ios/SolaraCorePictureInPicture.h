#pragma once

#import <AppKit/AppKit.h>

@class SolaraCoreWebView;

namespace solaracore_pip {

void WatchZoom();

void VideoEntered(SolaraCoreWebView *view, NSString *host);
void DocumentEntered();
void ClearCaptions(SolaraCoreWebView *view);
void CaptionReceived(SolaraCoreWebView *view, NSString *text, BOOL enabled, NSString *request, NSString *frame, double position, double duration);

void TabRequestedActivation(SolaraCoreWebView *view, NSString *reason);

}
